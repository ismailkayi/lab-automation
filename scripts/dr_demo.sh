#!/bin/bash
# Turnkey 2-Site MicroCloud DR Demo (menu 2) and non-destructive Demo Reset
# across all demo-profile environments (menu 13 > Reset demo environments / --reset-demos).
# shellcheck disable=SC2034,SC2120

DR_DEMO_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/dr-demo"
DR_DEMO_GUIDE="${LAB_OUTPUT_DIR:-${SCRIPT_DIR:-.}/output}/instructor/dr-demo-walkthrough.txt"
DR_SITE_A_PREFIX="sitea"
DR_SITE_B_PREFIX="siteb"
DR_SITE_A_WS="sitea_microcloud"
DR_SITE_B_WS="siteb_microcloud"
DR_PROJECT="dr-demo"

dr_demo_exec() {
    local node="$1"
    shift
    lxc exec "local:${node}" -- "$@" </dev/null 2>&1 | cat
    return "${PIPESTATUS[0]}"
}

# Runs a guest command quietly, surfacing its captured output on failure instead of swallowing stderr.
dr_demo_run() {
    local node="$1" out="" rc=0
    shift
    out="$(dr_demo_exec "$node" "$@")" || rc=$?
    if (( rc != 0 )); then
        log_warn "DR command failed on ${node} (rc=${rc}): $*"
        [[ -n "$out" ]] && printf '%s\n' "$out" >&2
        return "$rc"
    fi
    return 0
}

dr_demo_installed() {
    workspace_exists "$DR_SITE_A_WS" && workspace_exists "$DR_SITE_B_WS"
}

# Ensures all VMs of a workspace are started and responsive before running LXD commands.
dr_demo_ensure_site_running() {
    local ws="$1" lxd_prefix="${1//_/-}-" inst="" state="" _
    while IFS=, read -r inst state; do
        [[ -n "$inst" ]] || continue
        if [[ "$state" != "RUNNING" ]]; then
            log_info "Starting ${inst}..."
            lxc start "local:${inst}" </dev/null || return 1
        fi
    done < <(lxc list "local:^${lxd_prefix}" -c ns -f csv 2>/dev/null || true)

    local node1="${lxd_prefix}node-1"
    for _ in {1..36}; do
        if dr_demo_exec "$node1" lxc cluster list >/dev/null 2>&1; then
            return 0
        fi
        sleep 5
    done
    log_warn "Timed out waiting for LXD cluster readiness on ${node1}."
    return 1
}

# Idempotently configures/restores bidirectional cluster link, dr-link auth group,
# dr-demo project (Site A = leader, Site B = standby), demo workload (dr-app + appdata),
# and replicator to-site-b. Safe to re-run for Demo Reset after live switchover/failover!
dr_demo_configure_replication() {
    local node_a="${DR_SITE_A_WS//_/-}-node-1"
    local node_b="${DR_SITE_B_WS//_/-}-node-1"
    local tok="" link_tok="" b_mode=""

    print_section "Configuring 2-Site MicroCloud DR Replication (${DR_SITE_A_PREFIX} -> ${DR_SITE_B_PREFIX})"
    dr_demo_ensure_site_running "$DR_SITE_A_WS" || return 1
    dr_demo_ensure_site_running "$DR_SITE_B_WS" || return 1

    # 1. Mutual CLI remotes (site-b on Site A, site-a on Site B)
    # Note: LXD 6.x trust tokens embed the server certificate fingerprint, so --accept-certificate must not be passed.
    if ! dr_demo_exec "$node_a" bash -c "lxc remote list --format csv | cut -d, -f1 | grep -qx site-b" >/dev/null 2>&1; then
        log_info "Adding remote 'site-b' on ${node_a}..."
        tok="$(dr_demo_exec "$node_b" lxc config trust add --name "dr-${DR_SITE_A_PREFIX}-$(date +%s)" | awk 'NF {last=$0} END {print last}')" || return 1
        dr_demo_run "$node_a" lxc remote add site-b "$tok" || return 1
    fi
    if ! dr_demo_exec "$node_b" bash -c "lxc remote list --format csv | cut -d, -f1 | grep -qx site-a" >/dev/null 2>&1; then
        log_info "Adding remote 'site-a' on ${node_b}..."
        tok="$(dr_demo_exec "$node_a" lxc config trust add --name "dr-${DR_SITE_B_PREFIX}-$(date +%s)" | awk 'NF {last=$0} END {print last}')" || return 1
        dr_demo_run "$node_b" lxc remote add site-a "$tok" || return 1
    fi

    # 2. Dedicated auth group 'dr-link' & bidirectional cluster link
    dr_demo_run "$node_a" bash -c "lxc auth group show dr-link >/dev/null 2>&1 || lxc auth group create dr-link" || return 1
    dr_demo_run "$node_b" bash -c "lxc auth group show dr-link >/dev/null 2>&1 || lxc auth group create dr-link" || return 1

    if ! dr_demo_exec "$node_a" bash -c "lxc cluster link list --format csv | cut -d, -f1 | grep -qx site-b" >/dev/null 2>&1; then
        log_info "Creating bidirectional cluster link between ${DR_SITE_A_PREFIX} and ${DR_SITE_B_PREFIX}..."
        link_tok="$(dr_demo_exec "$node_a" lxc cluster link create site-b --auth-group dr-link | awk 'NF {last=$0} END {print last}')" || return 1
        dr_demo_run "$node_b" lxc cluster link create site-a --token "$link_tok" --auth-group dr-link || return 1
    fi

    # 3. Replicated project 'dr-demo', default profile devices & link entitlements on both sites
    local proj_setup_script='
set -euo pipefail
proj="$1"; peer="$2"
if ! lxc project show "$proj" >/dev/null 2>&1; then
    lxc project create "$proj" -c features.storage.volumes=true -c "replica.cluster=${peer}" </dev/null
else
    lxc project set "$proj" features.storage.volumes=true </dev/null
    lxc project set "$proj" "replica.cluster=${peer}" </dev/null
fi
lxc profile show default --project "$proj" | grep -q "root:" || \
    lxc profile device add default root disk path=/ pool=remote --project "$proj"
lxc profile show default --project "$proj" | grep -q "eth0:" || \
    lxc profile device add default eth0 nic network=default --project "$proj"
lxc auth group permission add dr-link project "$proj" operator 2>/dev/null || true
lxc auth group permission add dr-link project "$proj" can_edit 2>/dev/null || true
'
    dr_demo_run "$node_a" bash -c "$proj_setup_script" _ "$DR_PROJECT" "site-b" || return 1
    dr_demo_run "$node_b" bash -c "$proj_setup_script" _ "$DR_PROJECT" "site-a" || return 1

    # 4. Replicator & leader/standby role reconciliation (handles both fresh setup & post-failover reset!)
    dr_demo_run "$node_a" bash -c "lxc replicator show to-site-b --project '${DR_PROJECT}' >/dev/null 2>&1 || lxc replicator create to-site-b cluster=site-b --project '${DR_PROJECT}' </dev/null" || return 1

    local a_mode=""
    a_mode="$(dr_demo_exec "$node_a" lxc project show "$DR_PROJECT" 2>/dev/null | awk -F': *' '/^replica_mode:/ {print $2; exit}')"
    a_mode="${a_mode//[[:space:]\"]/}"
    b_mode="$(dr_demo_exec "$node_b" lxc project show "$DR_PROJECT" 2>/dev/null | awk -F': *' '/^replica_mode:/ {print $2; exit}')"
    b_mode="${b_mode//[[:space:]\"]/}"

    if [[ "$b_mode" == "leader" ]]; then
        log_info "Site B is currently leader from an earlier failover; failing back to Site A..."
        dr_demo_exec "$node_a" bash -c "lxc stop --all --force --project '${DR_PROJECT}' >/dev/null 2>&1 || true" >/dev/null
        [[ "$a_mode" == "leader" ]] && dr_demo_run "$node_a" lxc project demote-replica "$DR_PROJECT"
        dr_demo_exec "$node_b" bash -c "lxc stop --all --force --project '${DR_PROJECT}' >/dev/null 2>&1 || true" >/dev/null
        dr_demo_exec "$node_a" lxc replicator run to-site-b --restore --project "$DR_PROJECT" >/dev/null || true
        dr_demo_run "$node_b" lxc project demote-replica "$DR_PROJECT" || return 1
        dr_demo_run "$node_a" lxc project promote-replica "$DR_PROJECT" || return 1
    else
        if [[ "$b_mode" != "standby" ]]; then
            dr_demo_run "$node_b" lxc project demote-replica "$DR_PROJECT" || return 1
        fi
        if [[ "$a_mode" != "leader" ]]; then
            dr_demo_run "$node_a" lxc project promote-replica "$DR_PROJECT" || return 1
        fi
    fi

    # 5. Sample workloads on Site A ('dr-app' container + custom Ceph volume 'appdata', plus 'dr-vm' nested VM when KVM is present)
    if [[ "${DR_DEMO_RESET_CLEAN:-0}" == "1" ]]; then
        local purge_extra_script='
set -euo pipefail
proj="$1"
for inst in $(lxc list --format csv -c n --project "$proj"); do
    [[ "$inst" == "dr-app" || "$inst" == "dr-vm" || -z "$inst" ]] && continue
    lxc delete --force "$inst" --project "$proj" </dev/null
done
'
        dr_demo_run "$node_a" bash -c "$purge_extra_script" _ "$DR_PROJECT" || return 1
        dr_demo_run "$node_b" bash -c "$purge_extra_script" _ "$DR_PROJECT" || return 1
    fi
    log_info "Ensuring demo workloads (dr-app + Ceph volume appdata + dr-vm) in project '${DR_PROJECT}' on ${DR_SITE_A_PREFIX}..."
    local workload_script='
set -euo pipefail
proj="$1"; img="$2"
lxc storage volume show remote appdata --project "$proj" >/dev/null 2>&1 || \
    lxc storage volume create remote appdata --project "$proj" </dev/null
if ! lxc info dr-app --project "$proj" >/dev/null 2>&1; then
    lxc launch "$img" dr-app --project "$proj" </dev/null
elif [[ "$(lxc list ^dr-app$ -c s -f csv --project "$proj")" != "RUNNING" ]]; then
    lxc start dr-app --project "$proj" </dev/null
fi
lxc config device show dr-app --project "$proj" | grep -q "appdata:" || \
    lxc config device add dr-app appdata disk pool=remote source=appdata path=/data --project "$proj"
for _ in {1..30}; do
    lxc exec dr-app --project "$proj" -- true </dev/null >/dev/null 2>&1 && break
    sleep 2
done
lxc exec dr-app --project "$proj" -- bash -c '\''
if ! systemctl is-active --quiet dr-ts.service; then
    systemd-run --unit=dr-ts sh -c "while true; do date -Is >> /data/ts.log; sleep 5; done" >/dev/null 2>&1 || true
fi
'\'' </dev/null

if [[ -e /dev/kvm ]]; then
    if ! lxc info dr-vm --project "$proj" >/dev/null 2>&1; then
        lxc launch "$img" dr-vm --vm -c limits.cpu=1 -c limits.memory=1GiB --project "$proj" </dev/null
    elif [[ "$(lxc list ^dr-vm$ -c s -f csv --project "$proj")" != "RUNNING" ]]; then
        lxc start dr-vm --project "$proj" </dev/null
    fi
    for _ in {1..36}; do
        lxc exec dr-vm --project "$proj" -- true </dev/null >/dev/null 2>&1 && break
        sleep 2
    done
fi
'
    dr_demo_run "$node_a" bash -c "$workload_script" _ "$DR_PROJECT" "${UBUNTU_IMAGE:?}" || return 1

    # 6. Schedule & initial replication run to Site B
    log_info "Running replication sync (to-site-b) so ${DR_SITE_B_PREFIX} holds an up-to-date standby replica..."
    dr_demo_run "$node_a" lxc replicator set to-site-b 'schedule=*/5 * * * *' --project "$DR_PROJECT" || return 1
    dr_demo_run "$node_a" lxc replicator run to-site-b --project "$DR_PROJECT" || return 1
    log_success "2-Site DR replication is active: ${DR_SITE_A_PREFIX} (leader, dr-app + dr-vm RUNNING) -> ${DR_SITE_B_PREFIX} (standby, synced)."
}

dr_demo_write_walkthrough() {
    local with_cm="${1:-0}" ip_a="" ip_b="" cm_url=""
    ip_a="$(get_node_primary_ip "${DR_SITE_A_WS//_/-}-node-1" 2>/dev/null || echo "<sitea-node1-ip>")"
    ip_b="$(get_node_primary_ip "${DR_SITE_B_WS//_/-}-node-1" 2>/dev/null || echo "<siteb-node1-ip>")"
    if [[ -f "${CM_SETTINGS:-}" ]]; then
        cm_url="$(
            # shellcheck source=/dev/null
            source "$CM_SETTINGS"
            echo "https://${SUBNET_PREFIX}.220"
        )"
    fi

    umask 077
    mkdir -p "$DR_DEMO_STATE_DIR" "$(dirname "$DR_DEMO_GUIDE")"
    chmod 700 "$DR_DEMO_STATE_DIR" "$(dirname "$DR_DEMO_GUIDE")"
    cat > "$DR_DEMO_GUIDE" <<EOF
2-Site MicroCloud DR Demo — Live Walkthrough
==========================================================

Primary site (leader):   ${DR_SITE_A_WS}   UI: https://${ip_a}:8443   (project: ${DR_PROJECT})
Secondary site (standby): ${DR_SITE_B_WS}   UI: https://${ip_b}:8443   (project: ${DR_PROJECT})
EOF
    if (( with_cm == 1 )) && [[ -n "$cm_url" ]]; then
        cat >> "$DR_DEMO_GUIDE" <<EOF
Cluster Manager UI:      ${cm_url}   (credentials in menu 13 > Environment details or menu 9 > Show access)
EOF
    fi
    cat >> "$DR_DEMO_GUIDE" <<EOF

1. Inspect steady state (on ${DR_SITE_A_WS//_/-}-node-1):
   lxc exec local:${DR_SITE_A_WS//_/-}-node-1 -- bash
   lxc cluster link list
   lxc replicator info to-site-b --project ${DR_PROJECT}
   lxc list --project ${DR_PROJECT}                 # dr-app + dr-vm RUNNING on Site A
   lxc list site-b: --project ${DR_PROJECT}         # dr-app + dr-vm STOPPED standby copies on Site B

2. Planned zero-data-loss switchover (Site A -> Site B):
   lxc stop --all --project ${DR_PROJECT}
   lxc replicator run to-site-b --project ${DR_PROJECT}
   lxc project demote-replica ${DR_PROJECT}
   lxc project promote-replica site-b:${DR_PROJECT}
   lxc start --all site-b: --project ${DR_PROJECT}
   lxc exec site-b:dr-app --project ${DR_PROJECT} -- tail -n 3 /data/ts.log
   lxc list site-b: --project ${DR_PROJECT}         # dr-vm & dr-app now RUNNING on Site B

3. Reset back to initial state after the demo (from the lab host):
   ${LAB_CLI_NAME:-./orchestrate.sh} --reset-demos
EOF
    chmod 600 "$DR_DEMO_GUIDE"

    print_section "2-Site MicroCloud DR Demo Ready"
    ui_card_open "MicroCloud 2-Site DR" "sitea -> siteb · RUNNING"
    ui_card_kv "Primary (leader)" "${DR_SITE_A_WS} (https://${ip_a}:8443)"
    ui_card_kv "Secondary (standby)" "${DR_SITE_B_WS} (https://${ip_b}:8443)"
    ui_card_kv "Replicated project" "${DR_PROJECT} (dr-vm + dr-app + Ceph volume appdata)"
    if (( with_cm == 1 )) && [[ -n "$cm_url" ]]; then
        ui_card_kv "Cluster Manager" "${cm_url} (both sites enrolled)"
    fi
    ui_card_kv "Walkthrough guide" "$(lab_display_path "$DR_DEMO_GUIDE")"
    ui_card_close
    if (( with_cm == 1 )); then
        print_remote_tunnel_hint "172.30.0.0/16" "172.31.0.0/16"
    else
        print_remote_tunnel_hint "172.30.0.0/16"
    fi
}

# Deploys/resumes the 2-site MicroCloud DR demo, optionally installing & enrolling in Cluster Manager.
dr_demo_install() {
    local with_cm="${1:-0}" pending_cpu=0 pending_mem_mib=0

    scenario="microcloud"
    DEPLOYMENT_MODE="full"
    DEPLOYMENT_SCOPE="batch"
    MICROCLOUD_NODE_COUNT=3
    MICROCLOUD_NETWORK_MODE="standard-2nic"
    BATCH_LAB_COUNT=2
    BATCH_USER_PREFIXES=("$DR_SITE_A_PREFIX" "$DR_SITE_B_PREFIX")
    BATCH_WORKSPACE_NAMES=("$DR_SITE_A_WS" "$DR_SITE_B_WS")
    BATCH_INVENTORY_FILES=("inventory_${DR_SITE_A_WS}.yaml" "inventory_${DR_SITE_B_WS}.yaml")
    BATCH_OVN_UNDERLAY_CIDRS=()
    BATCH_CEPH_GENERAL_CIDRS=()

    if (( with_cm == 1 )) && ! cm_lxc info "local:${CM_VM}" >/dev/null 2>&1; then
        pending_cpu=6
        pending_mem_mib=$((12 * 1024))
    fi
    BATCH_RESERVED_CPU="$pending_cpu"
    BATCH_RESERVED_MEMORY_MIB="$pending_mem_mib"
    BATCH_RESERVED_MGMT_IPS=0

    if workspace_exists "$DR_SITE_A_WS"; then
        IFS='|' read -r MICROCLOUD_NODE_CPU MICROCLOUD_NODE_MEMORY_MB \
            MICROCLOUD_ROOT_DISK_GIB MICROCLOUD_CEPH_DISK_GIB MICROCLOUD_LOCAL_DISK_GIB \
            MICROCLOUD_NETWORK_MODE _ _ < <(get_microcloud_config_from_state "$DR_SITE_A_WS")
        log_info "Reusing existing per-node sizing from ${DR_SITE_A_WS}: ${MICROCLOUD_NODE_CPU} vCPU / $((MICROCLOUD_NODE_MEMORY_MB / 1024)) GB RAM"
    else
        configure_microcloud_sizing 3
    fi

    validate_batch_resource_names
    validate_batch_existing_workspaces

    print_section "2-Site MicroCloud DR Demo Plan"
    print_kv "Clusters" "2 x 3-node MicroCloud (${DR_SITE_A_WS} + ${DR_SITE_B_WS})"
    print_kv "Cluster Manager" "$( (( with_cm == 1 )) && echo "included (demo profile + auto-enrollment)" || echo "not requested" )"
    print_batch_capacity_plan || return 1
    echo ""
    if ! tb_ask_yes_no "Start unattended DR demo setup?" n; then
        echo "Cancelled."
        BATCH_RESERVED_CPU=0
        BATCH_RESERVED_MEMORY_MIB=0
        return 0
    fi

    BATCH_RESERVED_CPU=0
    BATCH_RESERVED_MEMORY_MIB=0

    if (( with_cm == 1 )); then
        log_info "Step: Installing or checking Cluster Manager (demo profile)..."
        SKIP_RESOURCE_PROMPT=1 CM_PROFILE=demo CM_SKIP_RAM_PROMPT=1 cm_install || return 1
    fi

    log_info "Step: Deploying / reconciling MicroCloud sites (${DR_SITE_A_WS}, ${DR_SITE_B_WS})..."
    run_batch_deployments || return 1

    dr_demo_configure_replication || return 1

    if (( with_cm == 1 )); then
        cm_enroll_microcloud_workspace "$DR_SITE_A_WS" "$DR_SITE_A_PREFIX" || return 1
        cm_enroll_microcloud_workspace "$DR_SITE_B_WS" "$DR_SITE_B_PREFIX" || return 1
    fi

    dr_demo_write_walkthrough "$with_cm"
    log_success "2-Site MicroCloud DR demo is ready."
}

# Resets MAAS demo machines back to Ready without deleting lab-maas.
dr_reset_maas_demo() {
    local _
    if ! maas_installed || [[ "$(maas_saved_profile)" != "demo" ]]; then
        return 0
    fi
    log_info "Resetting MAAS demo (releasing any deployed demo machines back to Ready)..."
    if [[ "$(maas_lxc list "local:^${MAAS_VM}$" -c s -f csv 2>/dev/null || true)" != "RUNNING" ]]; then
        maas_lxc start "local:${MAAS_VM}" || return 1
        for _ in {1..60}; do
            maas_lxc exec "local:${MAAS_VM}" -- true >/dev/null 2>&1 && break
            sleep 3
        done
    fi
    maas_lxc exec "local:${MAAS_VM}" -- bash -c '
set -euo pipefail
export PATH="$PATH:/snap/bin"
for _ in $(seq 1 30); do
    curl -fsS --max-time 5 "http://localhost:5240/MAAS/api/2.0/version/" >/dev/null 2>&1 && break
    sleep 3
done
maas login admin "http://localhost:5240/MAAS" "$(maas apikey --username admin)" >/dev/null
ids="$(maas admin machines read | jq -r ".[] | select((.hostname | startswith(\"maas-demo-\")) and .status_name != \"Ready\") | .status_name as \$st | .system_id")"
for sid in $ids; do
    echo "  Releasing MAAS demo machine ${sid}..."
    maas admin machine release "$sid" >/dev/null || true
done
for sid in $ids; do
    for _ in $(seq 1 60); do
        st="$(maas admin machine read "$sid" | jq -r ".status_name")"
        [[ "$st" == "Ready" ]] && break
        sleep 3
    done
done
' 2>&1 | cat || {
        log_warn "Could not reset all MAAS demo machines; check the MAAS UI."
        return 1
    }
    log_success "MAAS demo machines are Ready."
}

# Cleans disposable COS demo container and ensures demo VMs/containers are running.
dr_reset_cos_and_landscape_demos() {
    local inst=""
    if cos_installed && [[ "$(cos_saved_profile)" == "demo" ]]; then
        log_info "Resetting COS Lite demo (cleaning disposable workload container if present)..."
        if [[ "$(cos_lxc list "local:^${COS_VM}$" -c s -f csv 2>/dev/null || true)" != "RUNNING" ]]; then
            cos_lxc start "local:${COS_VM}" || return 1
        fi
        if cos_lxc info "local:cos-demo-workload" >/dev/null 2>&1; then
            cos_lxc delete --force "local:cos-demo-workload" || return 1
            log_info "Removed disposable container cos-demo-workload."
        fi
        log_success "COS Lite demo reset complete."
    fi

    if [[ "$(landscape_saved_profile 2>/dev/null || true)" == "demo" ]]; then
        local found=""
        found="$(landscape_instances 2>/dev/null || true)"
        if [[ -n "$found" ]]; then
            log_info "Ensuring Landscape demo server and client containers are running..."
            for inst in $found; do
                if [[ "$(landscape_status "$inst" 2>/dev/null || true)" != "RUNNING" ]]; then
                    landscape_lxc start "local:${inst}" || return 1
                fi
            done
            log_success "Landscape demo instances verified running."
        fi
    fi
}

# Non-destructive reset of all installed demo environments on this host (never touches training labs/profiles).
reset_all_demos() {
    local did_any=0 rc=0
    print_section "Resetting Demo Environments"

    if maas_installed && [[ "$(maas_saved_profile)" == "demo" ]]; then
        did_any=1
        dr_reset_maas_demo || rc=1
    fi
    if cos_installed && [[ "$(cos_saved_profile)" == "demo" ]]; then
        did_any=1
    fi
    if [[ "$(landscape_saved_profile 2>/dev/null || true)" == "demo" && -n "$(landscape_instances 2>/dev/null || true)" ]]; then
        did_any=1
    fi
    dr_reset_cos_and_landscape_demos || rc=1

    if dr_demo_installed; then
        did_any=1
        log_info "Resetting 2-Site MicroCloud DR demo (Site A -> leader, Site B -> standby)..."
        DR_DEMO_RESET_CLEAN=1 dr_demo_configure_replication || rc=1
    fi

    if (( did_any == 0 )); then
        log_info "No demo-profile environments (MAAS demo, COS demo, Landscape demo, or 2-Site DR demo) are currently installed."
        return 0
    fi
    if (( rc != 0 )); then
        log_warn "Demo reset completed with warnings; review messages above."
        return 1
    fi
    log_success "All installed demo environments have been reset to their clean initial state."
}

dr_demo_menu() {
    local reply=""
    print_section "MicroCloud 2-Site DR Demo"
    echo "  1) Deploy / resume 2-Site MicroCloud DR Demo (sitea + siteb + replicator)"
    echo "  2) Deploy / resume 2-Site MicroCloud DR + Cluster Manager Demo"
    echo "  3) Enroll existing DR sites (sitea, siteb) into Cluster Manager"
    echo "  0) Back to the main menu"
    echo ""
    read -r -p "Select [1]: " reply || return 0
    reply="${reply//[[:space:]]/}"
    case "$reply" in
        "" | 1) dr_demo_install 0 ;;
        2) dr_demo_install 1 ;;
        3)
            if ! dr_demo_installed; then
                log_warn "Deploy the 2-Site DR demo first (option 1 or 2)."
                return 1
            fi
            cm_enroll_microcloud_workspace "$DR_SITE_A_WS" "$DR_SITE_A_PREFIX" || return 1
            cm_enroll_microcloud_workspace "$DR_SITE_B_WS" "$DR_SITE_B_PREFIX"
            ;;
        0)
            echo "Cancelled."
            return 0
            ;;
        *)
            echo "Invalid selection. Enter 1, 2, 3 or 0."
            return 1
            ;;
    esac
}
