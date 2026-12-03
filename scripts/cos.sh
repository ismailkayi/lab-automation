#!/bin/bash
# COS Lite service (menu 11); sourced by orchestrate.sh. Supports two profiles:
#   - demo:     monitors this host's LXD (metrics and Loki lifecycle events);
#   - training: deploys an empty stack with a Node dashboard and a shared Viewer
#               account so participants can push metrics from their own nodes.

COS_VM="lab-cos"
COS_NETWORK="lab-cosbr0"
COS_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/cos"
COS_SETTINGS="${COS_STATE_DIR}/settings.env"
COS_ACCESS="${COS_STATE_DIR}/access.env"
COS_OUTPUT_DIR="${LAB_OUTPUT_DIR:-${SCRIPT_DIR:-.}/output}/shared-services/cos"
COS_COLLECTOR_CONFIG="${COS_OUTPUT_DIR}/otel-collector.yaml"
COS_PARTICIPANT_GUIDE="${COS_OUTPUT_DIR}/participant-instructions.txt"
COS_METRICS_PORT=8444

COS_VM_CPU="${COS_VM_CPU:-4}"
COS_VM_MEMORY_GIB="${COS_VM_MEMORY_GIB:-12}"
COS_VM_DISK_GIB="${COS_VM_DISK_GIB:-60}"

cos_lxc() { lxc --project default "$@" </dev/null; }

cos_component_for_profile() {
    if [[ "${1:-demo}" == "training" ]]; then
        echo "cos-training"
    else
        echo "cos-demo"
    fi
}

cos_saved_profile() {
    local owner=""
    if [[ -f "$COS_SETTINGS" ]]; then
        (
            # shellcheck source=/dev/null
            source "$COS_SETTINGS"
            echo "${PROFILE:-demo}"
        )
        return 0
    fi
    if [[ -d "${COS_STATE_DIR}/host-config" ]]; then
        echo "demo"
        return 0
    fi
    owner="$(cos_lxc config get "local:${COS_VM}" user.lab-automation.component 2>/dev/null)" || owner=""
    if [[ -z "$owner" ]]; then
        owner="$(cos_lxc network get "local:${COS_NETWORK}" user.lab-automation.component 2>/dev/null)" || owner=""
    fi
    case "$owner" in
        cos-training) echo "training" ;;
        cos-demo) echo "demo" ;;
    esac
}

cos_owned() {
    local kind="$1" name="$2" expected="${3:-}" owner=""
    if [[ "$kind" == "network" ]]; then
        owner="$(cos_lxc network get "local:${name}" user.lab-automation.component)" || return 1
    else
        owner="$(cos_lxc config get "local:${name}" user.lab-automation.component)" || return 1
    fi
    if [[ -n "$expected" ]]; then
        [[ "$owner" == "$expected" ]] && return 0
        if [[ "$owner" == "cos-demo" && "$expected" == "cos-training" ]]; then
            log_warn "${name} belongs to the COS demo profile; destroy it from menu 13 before installing the training profile."
            return 1
        fi
        if [[ "$owner" == "cos-training" && "$expected" == "cos-demo" ]]; then
            log_warn "${name} belongs to the COS training profile; destroy it from menu 13 before installing the demo profile."
            return 1
        fi
        log_warn "${name} is not owned by the COS ${PROFILE:-demo}; refusing to change it."
        return 1
    fi
    if [[ "$owner" != "cos-demo" && "$owner" != "cos-training" ]]; then
        log_warn "${name} is not owned by the COS demo; refusing to change it."
        return 1
    fi
}

cos_validate_sizing() {
    local var value
    for var in COS_VM_CPU COS_VM_MEMORY_GIB COS_VM_DISK_GIB; do
        case "$var" in
            COS_VM_CPU) value="$COS_VM_CPU" ;;
            COS_VM_MEMORY_GIB) value="$COS_VM_MEMORY_GIB" ;;
            COS_VM_DISK_GIB) value="$COS_VM_DISK_GIB" ;;
        esac
        if ! [[ "$value" =~ ^[1-9][0-9]*$ ]]; then
            log_warn "${var} must be a positive whole number (got '${value}')."
            return 1
        fi
    done
}

# Chooses the profile on first install; reruns reuse the saved profile without asking.
# Returns 2 when the user chooses 0 (Cancel).
cos_read_profile() {
    local saved="" reply=""
    if [[ -f "$COS_SETTINGS" ]]; then
        saved="$(cos_saved_profile)" || return 1
        if [[ -n "${COS_PROFILE:-}" && "$COS_PROFILE" != "$saved" ]]; then
            log_warn "COS Lite is already configured for the '${saved}' profile; destroy it from menu 13 before switching to '${COS_PROFILE}'."
            return 1
        fi
        COS_PROFILE="$saved"
        return 0
    fi

    if [[ -n "${COS_PROFILE:-}" ]]; then
        case "$COS_PROFILE" in
            demo | training) return 0 ;;
            *)
                log_warn "COS_PROFILE must be 'demo' or 'training' (got '${COS_PROFILE}')."
                return 1
                ;;
        esac
    fi

    print_section "COS Lite Profile"
    echo "  1) Demo (monitors this host's LXD)"
    echo "  2) Training (empty stack; participants send node metrics)"
    echo "  0) Cancel"
    echo ""
    while true; do
        if ! read -r -p "Select profile [1]: " reply; then
            COS_PROFILE="demo"
            return 0
        fi
        reply="${reply//[[:space:]]/}"
        case "$reply" in
            "" | 1 | demo)
                COS_PROFILE="demo"
                return 0
                ;;
            2 | training)
                COS_PROFILE="training"
                return 0
                ;;
            0)
                echo "Cancelled."
                return 2
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid COS Lite profile '${reply}'. Enter 1 (demo) or 2 (training)."
                    return 1
                fi
                echo "Invalid selection. Enter 1, 2 or 0."
                ;;
        esac
    done
}

cos_prepare_settings() {
    local profile="${COS_PROFILE:-demo}" saved="" subnet="" viewer_password=""
    case "$profile" in
        demo | training) ;;
        *)
            log_warn "Unsupported COS Lite profile '${profile}'."
            return 1
            ;;
    esac
    mkdir -p "$COS_STATE_DIR" || return 1
    chmod 700 "$COS_STATE_DIR" || return 1
    if [[ -f "$COS_SETTINGS" ]]; then
        saved="$(cos_saved_profile)" || return 1
        if [[ -n "${COS_PROFILE:-}" && "$COS_PROFILE" != "$saved" ]]; then
            log_warn "COS Lite is already configured for the '${saved}' profile; destroy it from menu 13 before switching to '${COS_PROFILE}'."
            return 1
        fi
        return 0
    fi
    if [[ "$profile" == "training" && -d "${COS_STATE_DIR}/host-config" ]]; then
        log_warn "Saved COS demo host-config records exist; destroy COS from menu 13 before installing the training profile."
        return 1
    fi
    subnet="$(cm_pick_subnet_prefix)" || { log_warn "Could not choose a free subnet for ${COS_NETWORK}."; return 1; }
    if [[ "$profile" == "training" ]]; then
        viewer_password="$(cm_random_password)" || return 1
        (
            umask 077
            printf 'PROFILE=%q\nSUBNET_PREFIX=%q\nTRAINING_PASSWORD=%q\n' \
                "$profile" "$subnet" "$viewer_password" > "$COS_SETTINGS"
        )
    else
        (
            umask 077
            printf 'PROFILE=%q\nSUBNET_PREFIX=%q\n' "$profile" "$subnet" > "$COS_SETTINGS"
        )
    fi
}

cos_ensure_infrastructure() {
    local _ component
    component="$(cos_component_for_profile "${PROFILE:-demo}")"
    if ! cos_lxc network show "local:${COS_NETWORK}" >/dev/null 2>&1; then
        log_info "Creating bridge ${COS_NETWORK} (${SUBNET_PREFIX}.0/24)."
        cos_lxc network create "local:${COS_NETWORK}" \
            ipv4.address="${SUBNET_PREFIX}.1/24" ipv4.nat=true ipv6.address=none \
            ipv4.dhcp.ranges="${SUBNET_PREFIX}.10-${SUBNET_PREFIX}.99" \
            "user.lab-automation.component=${component}" || return 1
    else
        cos_owned network "$COS_NETWORK" "$component" || return 1
    fi

    if ! cos_lxc info "local:${COS_VM}" >/dev/null 2>&1; then
        [[ -n "$LXD_STORAGE_POOL" ]] || { log_warn "No LXD storage pool selected. Run through ${LAB_CLI_NAME:-./orchestrate.sh}."; return 1; }
        check_service_resources "COS Lite" "$COS_VM_MEMORY_GIB" "$COS_VM_DISK_GIB" || return 1
        log_info "Creating VM ${COS_VM} (${COS_VM_CPU} vCPU, ${COS_VM_MEMORY_GIB} GiB RAM, ${COS_VM_DISK_GIB} GiB disk)."
        cos_lxc launch "$COS_VM_IMAGE" "local:${COS_VM}" --vm --network "$COS_NETWORK" \
            --storage "$LXD_STORAGE_POOL" -c "limits.cpu=${COS_VM_CPU}" -c "limits.memory=${COS_VM_MEMORY_GIB}GiB" \
            -d "root,size=${COS_VM_DISK_GIB}GiB" -c "user.lab-automation.component=${component}" || return 1
    else
        cos_owned instance "$COS_VM" "$component" || return 1
        if [[ "$(cos_lxc list "local:${COS_VM}" -c s -f csv)" != "RUNNING" ]]; then
            cos_lxc start "local:${COS_VM}" || return 1
        fi
    fi

    for _ in {1..60}; do
        cos_lxc exec "local:${COS_VM}" -- true >/dev/null 2>&1 && return 0
        sleep 5
    done
    log_warn "The LXD agent in ${COS_VM} did not start within 5 minutes."
    return 1
}

cos_host_check() {
    local key="$1" value="$2" current
    current="$(cos_lxc config get local: "$key")" || return 1
    if [[ -n "$current" && "$current" != "$value" ]]; then
        log_warn "Host LXD ${key} is already '${current}'; unset it to use the COS demo, then rerun menu 11."
        return 1
    fi
}

# Record only values we change from unset; equal pre-existing values are not ours.
cos_host_set() {
    local key="$1" value="$2" current
    cos_host_check "$key" "$value" || return 1
    current="$(cos_lxc config get local: "$key")" || return 1
    [[ "$current" == "$value" ]] && return 0
    [[ -z "$current" ]] || { log_warn "Host LXD ${key} changed during setup; rerun menu 11."; return 1; }
    (
        umask 077
        mkdir -p "${COS_STATE_DIR}/host-config" &&
            printf '%s\n' "$value" > "${COS_STATE_DIR}/host-config/${key}"
    ) || return 1
    if ! cos_lxc config set local: "${key}=${value}"; then
        rm -f -- "${COS_STATE_DIR}/host-config/${key}" || return 1
        return 1
    fi
}

cos_metrics_address() { echo "${SUBNET_PREFIX}.1:${COS_METRICS_PORT}"; }
cos_loki_url() { echo "http://${SUBNET_PREFIX}.200/cos-loki-0"; }

# Binding to the COS bridge limits exposure; it is not a firewall rule.
cos_enable_host_metrics() {
    local address authentication saved_address=""
    cos_host_check core.metrics_address "$(cos_metrics_address)" || return 1
    cos_host_check core.metrics_authentication false || return 1
    address="$(cos_lxc config get local: core.metrics_address)" || return 1
    authentication="$(cos_lxc config get local: core.metrics_authentication)" || return 1
    # LXD can omit an explicit true because it is the default. Only a partial
    # demo install may finish configuring an existing, authenticated listener.
    if [[ -n "$address" && -z "$authentication" ]]; then
        if [[ -f "${COS_STATE_DIR}/host-config/core.metrics_address" ]]; then
            saved_address="$(cat "${COS_STATE_DIR}/host-config/core.metrics_address")" || return 1
        fi
        if [[ "$address" != "$saved_address" || -f "${COS_STATE_DIR}/host-config/core.metrics_authentication" ]]; then
            log_warn "Host LXD core.metrics_authentication defaults to true for the existing metrics endpoint; refusing to disable it."
            return 1
        fi
    fi
    cos_host_set core.metrics_address "$(cos_metrics_address)" || return 1
    cos_host_set core.metrics_authentication false
}

# The LXD dashboard filters Loki events by instance="<Prometheus job>".
cos_enable_host_logs() {
    local _
    cos_host_check loki.api.url "$(cos_loki_url)" || return 1
    cos_host_check loki.instance "$LXD_JOB" || return 1
    cos_host_set loki.instance "$LXD_JOB" || return 1
    # LXD checks Loki's /ready only once, and Loki is briefly not ready after a restart.
    for _ in {1..12}; do
        cos_host_set loki.api.url "$(cos_loki_url)" && return 0
        sleep 10
    done
    log_warn "Host LXD could not reach Loki at $(cos_loki_url)/ready; rerun menu 11."
    return 1
}

cos_disable_host_monitoring() {
    local key saved current record
    if [[ ! -d "${COS_STATE_DIR}/host-config" ]]; then
        log_warn "No saved COS ownership record; host LXD monitoring settings are left unchanged."
        return 0
    fi
    for key in loki.api.url loki.instance core.metrics_address core.metrics_authentication; do
        record="${COS_STATE_DIR}/host-config/${key}"
        [[ -f "$record" ]] || continue
        saved="$(cat "$record")" || return 1
        [[ -n "$saved" ]] || { log_warn "Empty COS ownership record for ${key}; refusing cleanup."; return 1; }
        current="$(cos_lxc config get local: "$key")" || return 1
        if [[ "$current" == "$saved" ]]; then
            cos_lxc config unset local: "$key" || return 1
        elif [[ -n "$current" ]]; then
            log_warn "Host LXD ${key} changed since COS configured it; leaving it unchanged."
        fi
        rm -f -- "$record" || return 1
    done
    rmdir -- "${COS_STATE_DIR}/host-config"
}

cos_run_setup() {
    local -a versions=()
    version_env_args versions COS_
    cos_lxc file push "$COS_SETTINGS" "local:${COS_VM}/root/cos.env" --mode 0600 || return 1
    cos_lxc file push "${SCRIPT_DIR}/scripts/cos_guest.sh" "local:${COS_VM}/root/cos-setup.sh" --mode 0700 || return 1
    if [[ "${PROFILE:-demo}" == "training" ]]; then
        cos_lxc file push "${SCRIPT_DIR}/scripts/cos_node_dashboard.json" \
            "local:${COS_VM}/root/cos-node-dashboard.json" --mode 0644 || return 1
    fi
    log_info "Installing COS Lite inside ${COS_VM}; output is also saved to ${COS_STATE_DIR}/setup.log"
    cos_lxc exec "local:${COS_VM}" "${versions[@]}" -- bash /root/cos-setup.sh 2>&1 | tee -a "${COS_STATE_DIR}/setup.log"
    local -a status=("${PIPESTATUS[@]}")
    if (( status[0] != 0 || status[1] != 0 )); then
        log_warn "COS setup or writing setup.log failed."
        return 1
    fi
    cos_lxc file pull "local:${COS_VM}/root/cos-access.env" "$COS_ACCESS" || return 1
    chmod 600 "$COS_ACCESS"
}

cos_write_training_files() {
    local remote_write_url="${PROM_REMOTE_WRITE_URL:-http://${COS_IP}/cos-prometheus-0/api/v1/write}"
    local viewer_user="${TRAINING_USER:-training}"
    mkdir -p "$(dirname "$COS_COLLECTOR_CONFIG")" "$(dirname "$COS_PARTICIPANT_GUIDE")" || return 1
    chmod 700 "$(dirname "$COS_COLLECTOR_CONFIG")" || return 1
    (
        umask 077
        cat > "$COS_COLLECTOR_CONFIG" <<EOF
# OpenTelemetry Collector configuration for COS Lite training.
# Copy to /etc/otelcol/config.d/cos.yaml on your MicroCloud node, then replace
# <LAB_ID> (for example: student01) and <NODE_NAME> (the output of hostname).
receivers:
  hostmetrics:
    collection_interval: 15s
    scrapers:
      cpu:
        metrics:
          system.cpu.utilization:
            enabled: true
      load: {}
      memory:
        metrics:
          system.memory.utilization:
            enabled: true
      filesystem:
        metrics:
          system.filesystem.utilization:
            enabled: true
      network: {}

processors:
  batch: {}

exporters:
  prometheusremotewrite:
    endpoint: "${remote_write_url}"
    external_labels:
      lab_id: "<LAB_ID>"
      node: "<NODE_NAME>"

service:
  pipelines:
    metrics:
      receivers: [hostmetrics]
      processors: [batch]
      exporters: [prometheusremotewrite]
EOF
        cat > "$COS_PARTICIPANT_GUIDE" <<EOF
COS Lite Training — Participant Quick Guide
===========================================

Grafana URL:       http://${COS_IP}/cos-grafana
Node dashboard:    http://${COS_IP}${DASHBOARD_PATH}
Shared Viewer:     ${viewer_user} / ${TRAINING_PASSWORD}
Remote-write URL:  ${remote_write_url}

Follow the "Optional Lab: COS Lite Observability" tasks in the training document.
The block below is the collector setup for Task 1 and Task 2. Run it on each
MicroCloud member, with your own lab ID (for example student01):

LAB_ID="<YOUR_LAB_ID>"
sudo snap install opentelemetry-collector --channel=${COS_OTEL_COLLECTOR_CHANNEL}
sudo install -d -m 0755 /etc/otelcol/config.d
sudo tee /etc/otelcol/config.d/cos.yaml >/dev/null <<'OTEL_EOF'
receivers:
  hostmetrics:
    collection_interval: 15s
    scrapers:
      cpu:
        metrics:
          system.cpu.utilization:
            enabled: true
      load: {}
      memory:
        metrics:
          system.memory.utilization:
            enabled: true
      filesystem:
        metrics:
          system.filesystem.utilization:
            enabled: true
      network: {}

processors:
  batch: {}

exporters:
  prometheusremotewrite:
    endpoint: "${remote_write_url}"
    external_labels:
      lab_id: "__LAB_ID__"
      node: "__NODE_NAME__"

service:
  pipelines:
    metrics:
      receivers: [hostmetrics]
      processors: [batch]
      exporters: [prometheusremotewrite]
OTEL_EOF
sudo sed -i "s/__LAB_ID__/\${LAB_ID}/g; s/__NODE_NAME__/\$(hostname)/g" /etc/otelcol/config.d/cos.yaml
sudo snap start --enable opentelemetry-collector
EOF
    )
}

cos_check_web() {
    local path code
    for path in cos-catalogue cos-grafana/api/health; do
        code="$(curl -sS --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}' \
            "http://${COS_IP}/${path}")" || code="unreachable"
        if [[ "$code" != "200" ]]; then
            log_warn "http://${COS_IP}/${path} is not reachable from this host (HTTP ${code})."
            return 1
        fi
    done
}

cos_print_access() {
    if [[ "${PROFILE:-demo}" == "training" ]]; then
        print_section "COS Lite training"
        ui_card_open "COS Lite" "training · RUNNING"
        ui_card_kv "Catalogue" "http://${COS_IP}/cos-catalogue"
        ui_card_kv "Grafana" "http://${COS_IP}/cos-grafana"
        ui_card_kv "Instructor login" "admin / ${GRAFANA_PASSWORD}"
        ui_card_kv "Participant login" "${TRAINING_USER:-training} / ${TRAINING_PASSWORD} (Viewer)"
        ui_card_kv "Node dashboard" "http://${COS_IP}${DASHBOARD_PATH}"
        ui_card_kv "Remote write" "${PROM_REMOTE_WRITE_URL:-http://${COS_IP}/cos-prometheus-0/api/v1/write}"
        ui_card_kv "Collector snap" "sudo snap install opentelemetry-collector --channel=${COS_OTEL_COLLECTOR_CHANNEL}"
        ui_card_kv "Collector template" "$(lab_display_path "$COS_COLLECTOR_CONFIG")"
        ui_card_kv "Participant guide" "$(lab_display_path "$COS_PARTICIPANT_GUIDE")"
        ui_card_kv "Host LXD" "untouched (no automatic host metrics or Loki configuration)"
        ui_card_kv "Access" "Browsers on this host; remote browsers need route to ${SUBNET_PREFIX}.0/24"
        ui_card_close
        print_remote_tunnel_hint "172.31.0.0/16"
        return 0
    fi
    print_section "COS Lite demo"
    ui_card_open "COS Lite" "demo · RUNNING"
    ui_card_kv "Catalogue" "http://${COS_IP}/cos-catalogue"
    ui_card_kv "Grafana" "http://${COS_IP}/cos-grafana"
    ui_card_kv "Grafana login" "admin / ${GRAFANA_PASSWORD}"
    ui_card_kv "LXD dashboard" "http://${COS_IP}${DASHBOARD_PATH}"
    ui_card_kv "Prometheus" "http://${COS_IP}/cos-prometheus-0"
    ui_card_kv "Alertmanager" "http://${COS_IP}/cos-alertmanager"
    ui_card_kv "Monitored" "this host's LXD: metrics from $(cos_metrics_address), events to Loki"
    ui_card_kv "Access" "Browsers on this host; remote browsers need route to ${SUBNET_PREFIX}.0/24"
    ui_card_close
    print_remote_tunnel_hint "172.31.0.0/16"
}

cos_install() {
    local rc=0 already_configured=false
    if [[ ! -f "$COS_SETTINGS" ]] && cos_lxc info "local:${COS_VM}" >/dev/null 2>&1; then
        log_warn "${COS_VM} exists but its saved settings are missing; destroy it from menu 13 first."
        return 1
    fi
    if [[ ! -f "$COS_SETTINGS" ]] && cos_lxc network show "local:${COS_NETWORK}" >/dev/null 2>&1; then
        log_warn "${COS_NETWORK} exists but saved COS settings are missing; destroy it from menu 13 first."
        return 1
    fi
    cos_validate_sizing || return 1
    [[ -f "$COS_SETTINGS" ]] && already_configured=true
    cos_read_profile || rc=$?
    if (( rc == 2 )); then
        return 0
    fi
    (( rc == 0 )) || return 1
    if [[ "$already_configured" == "true" ]]; then
        log_info "Using saved COS Lite profile: ${COS_PROFILE} (destroy from menu 13 to switch profiles)."
    fi
    cos_prepare_settings || return 1
    # shellcheck source=/dev/null
    source "$COS_SETTINGS"
    PROFILE="${PROFILE:-${COS_PROFILE:-demo}}"
    cos_ensure_infrastructure || return 1
    if [[ "$PROFILE" == "training" ]]; then
        if ! cos_run_setup; then
            log_warn "Fix the reported problem and rerun menu 11; existing resources are kept."
            return 1
        fi
        # shellcheck source=/dev/null
        source "$COS_ACCESS"
        cos_write_training_files || return 1
        cos_check_web || return 1
        log_success "COS Lite training is ready."
        cos_print_access
        return 0
    fi
    cos_enable_host_metrics || return 1
    if ! cos_run_setup; then
        log_warn "Fix the reported problem and rerun menu 11; existing resources are kept."
        return 1
    fi
    # shellcheck source=/dev/null
    source "$COS_ACCESS"
    cos_enable_host_logs || return 1
    cos_check_web || return 1
    log_success "COS Lite demo is ready."
    cos_print_access
}

cos_installed() {
    [[ -f "$COS_SETTINGS" || -d "${COS_STATE_DIR}/host-config" ]] \
        || cos_lxc info "local:${COS_VM}" >/dev/null 2>&1 \
        || cos_lxc network show "local:${COS_NETWORK}" >/dev/null 2>&1
}

cos_destroy() {
    local vm_exists=false network_exists=false profile=""
    if ! cos_lxc info local: >/dev/null 2>&1; then
        log_warn "Local LXD is unavailable; the COS demo and its host settings were not removed."
        return 1
    fi
    profile="$(cos_saved_profile)"
    if cos_lxc info "local:${COS_VM}" >/dev/null 2>&1; then
        vm_exists=true
        cos_owned instance "$COS_VM" || return 1
    fi
    if cos_lxc network show "local:${COS_NETWORK}" >/dev/null 2>&1; then
        network_exists=true
        cos_owned network "$COS_NETWORK" || return 1
    fi
    if [[ "$profile" != "training" || -d "${COS_STATE_DIR}/host-config" ]]; then
        cos_disable_host_monitoring || return 1
    fi
    if [[ "$vm_exists" == "true" ]]; then
        cos_lxc delete --force "local:${COS_VM}" || return 1
    fi
    if [[ "$network_exists" == "true" ]]; then
        cos_lxc network delete "local:${COS_NETWORK}" || return 1
    fi
    rm -f -- "$COS_SETTINGS" "$COS_ACCESS" "$COS_COLLECTOR_CONFIG" \
        "$COS_PARTICIPANT_GUIDE" "${COS_STATE_DIR}/setup.log" || return 1
    if [[ "$profile" == "training" ]]; then
        log_success "COS Lite training removed; host LXD settings were not touched."
    else
        log_success "COS Lite demo removed; only unchanged host LXD settings recorded by this demo were reset."
    fi
}
