#!/bin/bash
# One-step MicroCloud Training + Shared Services orchestrator (menu 13) and
# per-participant access card generator. Sourced by orchestrate.sh, or run
# directly with --cards to regenerate access cards from the current host state.
# shellcheck disable=SC2034

TRAINING_ACCESS_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/training-access"
TRAINING_CARDS_DIR="${TRAINING_ACCESS_DIR}/cards"
TRAINING_INSTRUCTOR_SUMMARY="${TRAINING_ACCESS_DIR}/instructor-summary.txt"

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

    if [[ -f "${CM_SETTINGS:-}" ]]; then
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
}

# Refuses to start if any selected service is already installed in demo mode,
# if Cluster Manager already uses a different prefix, or if MAAS lacks KVM.
tb_check_prerequisites() {
    local saved="" cm_prefix=""
    if (( TB_USE_CM )) && [[ -f "${CM_SETTINGS:-}" ]]; then
        cm_prefix="$(
            # shellcheck source=/dev/null
            source "$CM_SETTINGS"
            echo "${PARTICIPANT_PREFIX:-}"
        )"
        if [[ -n "$cm_prefix" && -n "${TB_PREFIX:-}" && "$cm_prefix" != "$TB_PREFIX" ]]; then
            log_warn "Cluster Manager is already configured with prefix '${cm_prefix}' (requested '${TB_PREFIX}'). Use '${cm_prefix}' or destroy Cluster Manager from menu 8 first."
            return 1
        fi
    fi
    if (( TB_USE_LANDSCAPE )); then
        saved="$(landscape_saved_profile 2>/dev/null || true)"
        if [[ "$saved" == "demo" ]]; then
            log_warn "Landscape is currently installed with the 'demo' profile; destroy it from menu 8 first."
            return 1
        fi
    fi
    if (( TB_USE_COS )); then
        saved="$(cos_saved_profile 2>/dev/null || true)"
        if [[ "$saved" == "demo" ]]; then
            log_warn "COS Lite is currently installed with the 'demo' profile; destroy it from menu 8 first."
            return 1
        fi
    fi
    if (( TB_USE_MAAS )); then
        saved="$(maas_saved_profile 2>/dev/null || true)"
        if [[ "$saved" == "demo" ]]; then
            log_warn "MAAS is currently installed with the 'demo' profile; destroy it from menu 8 first."
            return 1
        fi
        if ! tb_lxc info "local:${MAAS_VM}" >/dev/null 2>&1; then
            maas_check_kvm || return 1
        fi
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

# Generates instructor-summary.txt and one card per MicroCloud training lab under cards/.
tb_write_access_cards() {
    local labs=() entry="" lab="" workspace="" scenario="" mode=""
    local mc_labs=() mc_workspaces=() i=0 partner="" card=""
    local nodes=() node_line="" node="" status="" ip=""
    local uplink="" gateway="" range="" routes=""
    local cm_url="" kc_url="" cm_inst_pw="" cm_kc_pw=""
    local ls_profile="" ls_ip="" ls_email="" ls_pw=""
    local cos_profile="" cos_ip="" cos_admin_pw="" cos_viewer="" cos_viewer_pw="" cos_dash="" cos_rw=""
    local maas_profile="" maas_ip="" maas_admin_pw="" maas_count=0 maas_url=""
    local cm_user="" cm_pw="" slot_idx=0 slot="" maas_user="" maas_pw="" maas_pool="" maas_machine=""
    declare -A partners=()

    umask 077
    mkdir -p "$TRAINING_ACCESS_DIR" "$TRAINING_CARDS_DIR" || return 1
    chmod 700 "$TRAINING_ACCESS_DIR" "$TRAINING_CARDS_DIR" || return 1
    rm -f -- "${TRAINING_CARDS_DIR}"/*.txt || return 1

    mapfile -t labs < <(lab_overview_list_labs)
    for entry in "${labs[@]}"; do
        read -r lab workspace scenario mode <<< "$entry"
        if [[ "$scenario" == "microcloud" && "$mode" == "training" ]]; then
            mc_labs+=("$lab")
            mc_workspaces+=("$workspace")
        fi
    done
    for i in "${!mc_labs[@]}"; do
        if (( i % 2 == 0 )); then
            partners["${mc_labs[$i]}"]="${mc_labs[$((i + 1))]:-instructor}"
        else
            partners["${mc_labs[$i]}"]="${mc_labs[$((i - 1))]}"
        fi
    done

    if [[ -f "${CM_STATE_DIR}/settings.env" ]]; then
        read -r cm_url kc_url cm_inst_pw cm_kc_pw < <(
            # shellcheck source=/dev/null
            source "${CM_STATE_DIR}/settings.env"
            printf '%s %s %s %s\n' "https://${SUBNET_PREFIX}.220" "http://${SUBNET_PREFIX}.210:8080/admin/" \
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
    fi

    # Write instructor-only summary (all admin credentials).
    {
        echo "MicroCloud Training + Shared Services — Instructor Summary"
        echo "=========================================================="
        echo ""
        echo "Participant labs: ${#mc_labs[@]}"
        echo "Access cards dir: ${TRAINING_CARDS_DIR}"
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
    } > "$TRAINING_INSTRUCTOR_SUMMARY"
    chmod 600 "$TRAINING_INSTRUCTOR_SUMMARY"

    # Write one self-contained card per participant MicroCloud training lab.
    for i in "${!mc_labs[@]}"; do
        lab="${mc_labs[$i]}"
        workspace="${mc_workspaces[$i]}"
        partner="${partners[$lab]:-instructor}"
        card="${TRAINING_CARDS_DIR}/${lab}.txt"
        mapfile -t nodes < <(lab_overview_nodes "${workspace//_/-}-")
        uplink="$(get_microcloud_uplink_cidr "$workspace" 2>/dev/null || true)"
        gateway="" range="" routes=""
        if [[ "$uplink" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            gateway="$(microcloud_uplink_gateway "$uplink")"
            range="$(microcloud_uplink_ovn_range "$uplink")"
            routes="$(microcloud_uplink_forward_routes "$uplink")"
        fi

        {
            echo "Participant Access Card: ${lab}"
            echo "=========================================================="
            echo "DR Partner: ${partner}"
            echo ""
            echo "[MicroCloud Lab Nodes]"
            for node_line in "${nodes[@]}"; do
                IFS='|' read -r node status ip <<< "$node_line"
                printf '  %-14s %-10s %s\n' "$node" "$status" "$ip"
            done
            echo "  SSH: ssh -i ~/.ssh/id_rsa_lab ubuntu@<NODE_IP>"
            if [[ -n "$gateway" ]]; then
                echo ""
                echo "[OVN Uplink (microcloud init)]"
                echo "  Gateway:            ${gateway}"
                echo "  Address range:      ${range}"
                echo "  DNS:                ${MICROCLOUD_UPLINK_DNS}"
                echo "  UPLINK ipv4.routes: ${routes}"
            fi

            if [[ -n "$cm_url" ]]; then
                cm_user="$lab"
                cm_pw="admingroup$((i + 1))"
                if [[ -f "${CM_STATE_DIR}/participant-access.csv" ]]; then
                    local csv_line=""
                    csv_line="$(awk -F, -v u="$lab" 'NR > 1 && $1 == u {print $1 "," $2; exit}' "${CM_STATE_DIR}/participant-access.csv")"
                    if [[ -n "$csv_line" ]]; then
                        cm_user="${csv_line%%,*}"
                        cm_pw="${csv_line#*,}"
                    fi
                fi
                echo ""
                echo "[Cluster Manager]"
                echo "  Web UI:   ${cm_url}   (accept the self-signed certificate)"
                echo "  Login:    ${cm_user} / ${cm_pw}"
            fi

            if [[ -n "$ls_email" ]]; then
                echo ""
                echo "[Landscape (Optional Lab)]"
                echo "  Web UI:   https://${ls_ip:-<server-ip>}/   (accept the self-signed certificate)"
                echo "  Login:    ${ls_email} / ${ls_pw}   (shared; filter with tag:${lab})"
                echo "  Register: sudo bash register-node.sh ${lab}"
            fi

            if [[ -n "$cos_ip" ]]; then
                echo ""
                echo "[COS Lite (Optional Lab)]"
                echo "  Grafana:        http://${cos_ip}/cos-grafana"
                echo "  Nodes view:     http://${cos_ip}${cos_dash}"
                echo "  Login (Viewer): ${cos_viewer} / ${cos_viewer_pw}"
                echo "  Lab ID filter:  ${lab}"
                echo ""
                echo "  Run on each MicroCloud member to push node metrics:"
                echo "  sudo snap install opentelemetry-collector --channel=${COS_OTEL_COLLECTOR_CHANNEL}"
                echo "  sudo install -d -m 0755 /etc/otelcol/config.d"
                echo "  sudo tee /etc/otelcol/config.d/cos.yaml >/dev/null <<'OTEL_EOF'"
                echo "  receivers:"
                echo "    hostmetrics:"
                echo "      collection_interval: 15s"
                echo "      scrapers:"
                echo "        cpu: {metrics: {system.cpu.utilization: {enabled: true}}}"
                echo "        load: {}"
                echo "        memory: {metrics: {system.memory.utilization: {enabled: true}}}"
                echo "        filesystem: {metrics: {system.filesystem.utilization: {enabled: true}}}"
                echo "        network: {}"
                echo "  processors:"
                echo "    batch: {}"
                echo "  exporters:"
                echo "    prometheusremotewrite:"
                echo "      endpoint: \"${cos_rw}\""
                echo "      external_labels:"
                echo "        lab_id: \"${lab}\""
                echo "        node: \"__NODE_NAME__\""
                echo "  service:"
                echo "    pipelines:"
                echo "      metrics:"
                echo "        receivers: [hostmetrics]"
                echo "        processors: [batch]"
                echo "        exporters: [prometheusremotewrite]"
                echo "  OTEL_EOF"
                echo "  sudo sed -i 's/^  //' /etc/otelcol/config.d/cos.yaml"
                echo "  sudo sed -i \"s/__NODE_NAME__/\$(hostname)/g\" /etc/otelcol/config.d/cos.yaml"
                echo "  sudo snap start --enable opentelemetry-collector"
            fi

            if [[ -n "$maas_url" && "$maas_count" =~ ^[1-9][0-9]*$ ]]; then
                if (( maas_count >= ${#mc_labs[@]} )); then
                    slot_idx=$((i + 1))
                elif (( (i / 2) + 1 <= maas_count )); then
                    slot_idx=$(( (i / 2) + 1 ))
                else
                    slot_idx=$(( (i % maas_count) + 1 ))
                fi
                slot="$(printf '%02d' "$slot_idx")"
                maas_user="lab${slot}"
                maas_pw="admingroup${slot_idx}"
                maas_pool="lab-${slot}"
                maas_machine="maas-lab-${slot}"
                echo ""
                echo "[MAAS (Optional Lab — Web UI only)]"
                echo "  Web UI:   ${maas_url}"
                echo "  Login:    ${maas_user} / ${maas_pw}"
                echo "  Pool:     ${maas_pool}   (Machine: ${maas_machine})"
            fi
        } > "$card"
        chmod 600 "$card"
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

    tb_write_access_cards || log_warn "Could not generate participant access cards."
    lab_overview || log_warn "Could not show the lab overview. Run menu option 7 to retry."

    print_section "Training Environment Ready"
    print_kv "Instructor summary" "$TRAINING_INSTRUCTOR_SUMMARY"
    print_kv "Participant cards" "$TRAINING_CARDS_DIR"
    log_success "Complete training environment is ready."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    cd "$SCRIPT_DIR" || exit 1
    # shellcheck source=../orchestrate.sh
    source "${SCRIPT_DIR}/orchestrate.sh"
    if [[ "${1:-}" == "--cards" ]]; then
        tb_write_access_cards
        log_success "Participant access cards written to ${TRAINING_CARDS_DIR}"
    else
        training_bundle_install
    fi
fi
