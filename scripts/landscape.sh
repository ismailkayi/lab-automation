#!/bin/bash
# Landscape service (menu 10); sourced by orchestrate.sh. Supports two profiles:
#   - demo:     server + 3 auto-registered demo clients (Ubuntu releases from versions.env);
#   - training: empty server (0 demo clients, auto-accept with registration key) with
#               exported CA and a ready-to-run register-node.sh script for participants.

LANDSCAPE_VM="lab-landscape"
LANDSCAPE_FQDN="landscape.demo.internal"
LANDSCAPE_CLIENT_PREFIX="lab-landscape-client"
LANDSCAPE_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/landscape"
LANDSCAPE_SETTINGS="${LANDSCAPE_STATE_DIR}/settings.env"
LANDSCAPE_OUTPUT_DIR="${LAB_OUTPUT_DIR:-${SCRIPT_DIR:-.}/output}/shared-services/landscape"
LANDSCAPE_CA_FILE="${LANDSCAPE_OUTPUT_DIR}/landscape-ca.pem"
LANDSCAPE_REGISTER_SCRIPT="${LANDSCAPE_OUTPUT_DIR}/register-node.sh"
LANDSCAPE_PARTICIPANT_GUIDE="${LANDSCAPE_OUTPUT_DIR}/participant-instructions.txt"

LANDSCAPE_VM_CPU="${LANDSCAPE_VM_CPU:-2}"
LANDSCAPE_VM_MEMORY_GIB="${LANDSCAPE_VM_MEMORY_GIB:-8}"
LANDSCAPE_VM_DISK_GIB="${LANDSCAPE_VM_DISK_GIB:-40}"

landscape_lxc() { lxc --project default "$@" </dev/null; }

landscape_component_for_profile() {
    if [[ "${1:-demo}" == "training" ]]; then
        echo "landscape-training"
    else
        echo "landscape-demo"
    fi
}

landscape_saved_profile() {
    local owner=""
    if [[ -f "$LANDSCAPE_SETTINGS" ]]; then
        (
            # shellcheck source=/dev/null
            source "$LANDSCAPE_SETTINGS"
            echo "${PROFILE:-demo}"
        )
        return 0
    fi
    owner="$(landscape_lxc config get "local:${LANDSCAPE_VM}" user.lab-automation.component 2>/dev/null)" || owner=""
    case "$owner" in
        landscape-training) echo "training" ;;
        landscape-demo) echo "demo" ;;
    esac
}

landscape_validate_sizing() {
    local var value
    for var in LANDSCAPE_VM_CPU LANDSCAPE_VM_MEMORY_GIB LANDSCAPE_VM_DISK_GIB; do
        case "$var" in
            LANDSCAPE_VM_CPU) value="$LANDSCAPE_VM_CPU" ;;
            LANDSCAPE_VM_MEMORY_GIB) value="$LANDSCAPE_VM_MEMORY_GIB" ;;
            LANDSCAPE_VM_DISK_GIB) value="$LANDSCAPE_VM_DISK_GIB" ;;
        esac
        if ! [[ "$value" =~ ^[1-9][0-9]*$ ]]; then
            log_warn "${var} must be a positive whole number (got '${value}')."
            return 1
        fi
    done
}

# Chooses the profile on first install; reruns reuse the saved profile without asking.
# Returns 2 when the user chooses 0 (Cancel).
landscape_read_profile() {
    local saved="" reply=""
    if [[ -f "$LANDSCAPE_SETTINGS" ]]; then
        saved="$(landscape_saved_profile)" || return 1
        if [[ -n "${LANDSCAPE_PROFILE:-}" && "$LANDSCAPE_PROFILE" != "$saved" ]]; then
            log_warn "Landscape is already configured for the '${saved}' profile; destroy it from menu 13 before switching to '${LANDSCAPE_PROFILE}'."
            return 1
        fi
        LANDSCAPE_PROFILE="$saved"
        return 0
    fi

    if [[ -n "${LANDSCAPE_PROFILE:-}" ]]; then
        case "$LANDSCAPE_PROFILE" in
            demo | training) return 0 ;;
            *)
                log_warn "LANDSCAPE_PROFILE must be 'demo' or 'training' (got '${LANDSCAPE_PROFILE}')."
                return 1
                ;;
        esac
    fi

    print_section "Landscape Profile"
    echo "  1) Demo (server + Ubuntu ${LANDSCAPE_CLIENT_RELEASES//,//} demo clients)"
    echo "  2) Training (empty server; participants register their own nodes)"
    echo "  0) Cancel"
    echo ""
    while true; do
        if ! read -r -p "Select profile [1]: " reply; then
            LANDSCAPE_PROFILE="demo"
            return 0
        fi
        reply="${reply//[[:space:]]/}"
        case "$reply" in
            "" | 1 | demo)
                LANDSCAPE_PROFILE="demo"
                return 0
                ;;
            2 | training)
                LANDSCAPE_PROFILE="training"
                return 0
                ;;
            0)
                echo "Cancelled."
                return 2
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid Landscape profile '${reply}'. Enter 1 (demo) or 2 (training)."
                    return 1
                fi
                echo "Invalid selection. Enter 1, 2 or 0."
                ;;
        esac
    done
}

# Runs inside an instance; prints "not attached", "attached; enabled: ..." or, with "detach", "detached".
LANDSCAPE_PRO_PY='
import json, subprocess, sys
def api(endpoint):
    out = subprocess.run(["pro", "api", endpoint], capture_output=True, text=True, check=True).stdout
    return json.loads(out)["data"]["attributes"]
if not api("u.pro.status.is_attached.v1")["is_attached"]:
    print("not attached")
elif sys.argv[1:] == ["detach"]:
    subprocess.run(["pro", "detach", "--assume-yes"], capture_output=True, check=True)
    print("detached")
else:
    names = [s["name"] for s in api("u.pro.status.enabled_services.v1")["enabled_services"]]
    print("attached; enabled: " + (", ".join(names) or "none"))
'

landscape_pro() { landscape_lxc exec "local:$1" -- python3 -c "$LANDSCAPE_PRO_PY" "${@:2}"; }

# Asked once per run; an exported LANDSCAPE_PRO_TOKEN (even empty) skips the question.
landscape_read_pro_token() {
    local token=""
    [[ -n "${LANDSCAPE_PRO_TOKEN+set}" ]] && return 0
    echo "An Ubuntu Pro token attaches the demo clients and enables ESM Infra and ESM Apps."
    echo "A free personal token (up to 5 machines) is available at https://ubuntu.com/pro."
    read -r -p "Ubuntu Pro token (press Enter to skip): " token || token=""
    LANDSCAPE_PRO_TOKEN="${token//[[:space:]]/}"
}

landscape_status() { landscape_lxc list "local:^${1}$" -c s -f csv; }

landscape_owned() {
    local name="$1" expected="${2:-}" owner=""
    owner="$(landscape_lxc config get "local:${name}" user.lab-automation.component)" || return 1
    if [[ -n "$expected" ]]; then
        [[ "$owner" == "$expected" ]] && return 0
        if [[ "$owner" == "landscape-demo" && "$expected" == "landscape-training" ]]; then
            log_warn "${name} belongs to the Landscape demo profile; destroy it from menu 13 before installing the training profile."
            return 1
        fi
        if [[ "$owner" == "landscape-training" && "$expected" == "landscape-demo" ]]; then
            log_warn "${name} belongs to the Landscape training profile; destroy it from menu 13 before installing the demo profile."
            return 1
        fi
        log_warn "${name} is not owned by this Landscape ${PROFILE:-demo}; refusing to change it."
        return 1
    fi
    if [[ "$owner" != "landscape-demo" && "$owner" != "landscape-training" ]]; then
        log_warn "${name} is not owned by this Landscape demo; refusing to change it."
        return 1
    fi
}

# Letters and digits only: a leading "-" would be parsed as an option by bootstrap-account.
landscape_random_secret() {
    python3 -c 'import secrets, string; a = string.ascii_letters + string.digits; print("".join(secrets.choice(a) for _ in range(24)))'
}

landscape_prepare_settings() {
    local profile="${LANDSCAPE_PROFILE:-demo}" saved="" password="" key=""
    case "$profile" in
        demo | training) ;;
        *)
            log_warn "Unsupported Landscape profile '${profile}'."
            return 1
            ;;
    esac
    mkdir -p "$LANDSCAPE_STATE_DIR" || return 1
    chmod 700 "$LANDSCAPE_STATE_DIR" || return 1
    if [[ -f "$LANDSCAPE_SETTINGS" ]]; then
        saved="$(landscape_saved_profile)" || return 1
        if [[ -n "${LANDSCAPE_PROFILE:-}" && "$LANDSCAPE_PROFILE" != "$saved" ]]; then
            log_warn "Landscape is already configured for the '${saved}' profile; destroy it from menu 13 before switching to '${LANDSCAPE_PROFILE}'."
            return 1
        fi
        return 0
    fi
    password="$(landscape_random_secret)" || return 1
    key="$(landscape_random_secret)" || return 1
    (
        umask 077
        printf 'PROFILE=%q\nFQDN=%q\nADMIN_EMAIL=%q\nADMIN_PASSWORD=%q\nREGISTRATION_KEY=%q\n' \
            "$profile" "$LANDSCAPE_FQDN" "instructor@landscape.internal" \
            "$password" "$key" \
            > "$LANDSCAPE_SETTINGS"
    )
}

landscape_wait_agent() {
    local instance="$1" _
    for _ in {1..84}; do
        landscape_lxc exec "local:${instance}" -- true >/dev/null 2>&1 && return 0
        sleep 5
    done
    log_warn "Timed out waiting for the LXD agent in ${instance}."
    return 1
}

landscape_ip() {
    landscape_lxc list "local:$1" --format json | python3 -c '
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
' "$1"
}

landscape_ensure_instance() {
    local name="$1" kind="$2" image="$3" _ ip component
    local -a options=()
    component="$(landscape_component_for_profile "${PROFILE:-demo}")"
    if landscape_lxc info "local:${name}" >/dev/null 2>&1; then
        landscape_owned "$name" "$component" || return 1
        if [[ "$(landscape_status "$name")" != "RUNNING" ]]; then
            landscape_lxc start "local:${name}" || return 1
        fi
    else
        [[ -n "$LXD_NETWORK_NAME" && -n "$LXD_STORAGE_POOL" ]] || {
            log_warn "No LXD network/storage selected. Run through ${LAB_CLI_NAME:-./orchestrate.sh}."
            return 1
        }
        if [[ "$kind" == "server" ]]; then
            check_service_resources "Landscape" "$LANDSCAPE_VM_MEMORY_GIB" "$LANDSCAPE_VM_DISK_GIB" || return 1
            options=(--vm -c "limits.cpu=${LANDSCAPE_VM_CPU}" -c "limits.memory=${LANDSCAPE_VM_MEMORY_GIB}GiB" -d "root,size=${LANDSCAPE_VM_DISK_GIB}GiB")
        else
            options=(-c limits.cpu=1 -c limits.memory=512MiB -d "root,size=8GiB")
        fi
        landscape_lxc launch "$image" "local:${name}" \
            --network "$LXD_NETWORK_NAME" --storage "$LXD_STORAGE_POOL" \
            -c "user.lab-automation.component=${component}" "${options[@]}" || return 1
    fi
    landscape_wait_agent "$name" || return 1
    [[ "$kind" == "server" ]] || return 0
    for _ in {1..60}; do
        if ip="$(landscape_ip "$name" 2>/dev/null)"; then
            break
        fi
        sleep 2
    done
    [[ -n "${ip:-}" ]] || { log_warn "No IPv4 address for ${name}."; return 1; }
    # Keep the advertised browser URL stable across server restarts.
    landscape_lxc config device set "local:${name}" eth0 ipv4.address="$ip"
}

landscape_run_setup() {
    local ip="$1"
    local -a versions=()
    version_env_args versions LANDSCAPE_
    landscape_lxc file push "$LANDSCAPE_SETTINGS" "local:${LANDSCAPE_VM}/root/landscape.env" --mode 0600 || return 1
    landscape_lxc file push "${SCRIPT_DIR}/scripts/landscape_guest.sh" \
        "local:${LANDSCAPE_VM}/root/landscape-setup.sh" --mode 0700 || return 1
    log_info "Installing or checking the Landscape server; output is also saved to ${LANDSCAPE_STATE_DIR}/setup.log"
    landscape_lxc exec "local:${LANDSCAPE_VM}" --env "SERVER_IP=${ip}" "${versions[@]}" -- bash /root/landscape-setup.sh 2>&1 \
        | tee -a "${LANDSCAPE_STATE_DIR}/setup.log"
    local -a status=("${PIPESTATUS[@]}")
    if (( status[0] != 0 || status[1] != 0 )); then
        log_warn "Landscape setup or writing setup.log failed."
        return 1
    fi
}

landscape_check_web() {
    local ip="$1" _ response
    for _ in {1..60}; do
        response="$(curl -ksS --noproxy "$ip" --connect-timeout 5 --max-time 10 \
            --location --max-redirs 5 --output /dev/null --write-out '%{http_code} %{remote_ip}' \
            "https://${ip}/")" || response="unreachable"
        [[ "$response" == "200 ${ip}" ]] && return 0
        sleep 5
    done
    log_warn "Landscape at https://${ip}/ did not become ready (last HTTP status and peer: ${response})."
    return 1
}

landscape_setup_client() {
    local ip="$1" client="$2" tmp rc=0
    tmp="$(mktemp -d "${LANDSCAPE_STATE_DIR}/client.XXXXXX")" || return 1
    {
        (
            umask 077
            printf 'FQDN=%q\nSERVER_IP=%q\nREGISTRATION_KEY=%q\nPRO_TOKEN=%q\n' \
                "$FQDN" "$ip" "$REGISTRATION_KEY" "${LANDSCAPE_PRO_TOKEN:-}" > "$tmp/client.env"
        ) &&
        landscape_lxc file pull "local:${LANDSCAPE_VM}/etc/ssl/certs/landscape_server_ca.crt" "$tmp/server.pem" &&
        landscape_lxc file push "$tmp/client.env" "local:${client}/root/landscape-client.env" --mode 0600 &&
        landscape_lxc file push "$tmp/server.pem" "local:${client}/root/landscape-server.pem" --mode 0600 &&
        landscape_lxc file push "${SCRIPT_DIR}/scripts/landscape_client.sh" \
            "local:${client}/root/landscape-client-setup.sh" --mode 0700 &&
        landscape_client_exec "$client"
    } || rc=1
    rm -f -- "$tmp/client.env" "$tmp/server.pem"
    rmdir -- "$tmp"
    return "$rc"
}

landscape_client_exec() {
    # Snap lxc drops exec output when stdout is a regular file; a pipe keeps it working.
    landscape_lxc exec "local:$1" -- bash /root/landscape-client-setup.sh 2>&1 | cat
    return "${PIPESTATUS[0]}"
}

landscape_write_training_files() {
    local ip="$1" ca_content=""
    mkdir -p "$(dirname "$LANDSCAPE_CA_FILE")" "$(dirname "$LANDSCAPE_REGISTER_SCRIPT")" "$(dirname "$LANDSCAPE_PARTICIPANT_GUIDE")" || return 1
    chmod 700 "$(dirname "$LANDSCAPE_CA_FILE")" || return 1
    landscape_lxc file pull "local:${LANDSCAPE_VM}/etc/ssl/certs/landscape_server_ca.crt" "$LANDSCAPE_CA_FILE" || return 1
    chmod 600 "$LANDSCAPE_CA_FILE" || return 1
    ca_content="$(cat "$LANDSCAPE_CA_FILE")" || return 1
    (
        umask 077
        cat > "$LANDSCAPE_REGISTER_SCRIPT" <<EOF
#!/bin/bash
# Registers a participant MicroCloud node with the shared Landscape training server.
# Usage: sudo bash register-node.sh <lab_id>   (for example: sudo bash register-node.sh student01)
set -euo pipefail

if (( EUID != 0 )); then
    echo "Run this script with sudo: sudo bash \$0 <lab_id>" >&2
    exit 1
fi

LAB_ID="\${1:-}"
if [[ ! "\$LAB_ID" =~ ^[a-z0-9][a-z0-9-]{0,31}\$ ]]; then
    echo "Usage: sudo bash \$0 <lab_id>  (lowercase letters, digits and hyphens, e.g. student01)" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
if ! dpkg-query -W -f='\${db:Status-Status}' landscape-client 2>/dev/null | grep -qx installed; then
    apt-get -q -o DPkg::Lock::Timeout=600 update
    apt-get -y -q -o DPkg::Lock::Timeout=600 install landscape-client ca-certificates
fi

if ! grep -qF "${ip} ${FQDN}" /etc/hosts; then
    printf '%s %s\n' "${ip}" "${FQDN}" >> /etc/hosts
fi

install -d -m 0755 /etc/landscape
cat > /etc/landscape/server.pem <<'CA_EOF'
${ca_content}
CA_EOF
chmod 0644 /etc/landscape/server.pem

if landscape-config --is-registered >/dev/null 2>&1; then
    echo "\$(hostname) is already registered with Landscape."
    exit 0
fi

landscape-config --silent --account-name standalone \\
    --computer-title "\$(hostname)" \\
    --url "https://${FQDN}/message-system" --ping-url "http://${FQDN}/ping" \\
    --ssl-public-key /etc/landscape/server.pem --registration-key="${REGISTRATION_KEY}" \\
    --tags "\$LAB_ID" --script-users root --include-manager-plugins ScriptExecution

echo "Registered \$(hostname) with Landscape (tag: \${LAB_ID}). Inventory may take 1-2 minutes to appear."
EOF
        chmod 700 "$LANDSCAPE_REGISTER_SCRIPT"
        cat > "$LANDSCAPE_PARTICIPANT_GUIDE" <<EOF
Landscape ${LANDSCAPE_RELEASE} Training — Participant Quick Guide
==================================================

Landscape Web UI:  https://${ip}/   (accept the self-signed certificate)
Shared Login:      ${ADMIN_EMAIL} / ${ADMIN_PASSWORD}
Registration key:  ${REGISTRATION_KEY}
Register script:   ${LANDSCAPE_REGISTER_SCRIPT}

Follow the "Optional Lab: Landscape Fleet Management" tasks in the training document.
Copy register-node.sh to your MicroCloud member (or paste its contents) and run it
with your own lab name (for example student01):

  sudo bash register-node.sh <YOUR_LAB_ID>

Nodes registered with the key are accepted automatically. Always filter Instances
by your own tag (tag:<YOUR_LAB_ID>) and make changes only on your own nodes.
EOF
    )
}

landscape_instances() {
    local component="${1:-}" profile=""
    if [[ -n "$component" ]]; then
        landscape_lxc list local: "user.lab-automation.component=${component}" -c n -f csv
        return $?
    fi
    profile="$(landscape_saved_profile)"
    if [[ -n "$profile" ]]; then
        landscape_lxc list local: "user.lab-automation.component=$(landscape_component_for_profile "$profile")" -c n -f csv
        return $?
    fi
    {
        landscape_lxc list local: user.lab-automation.component=landscape-demo -c n -f csv
        landscape_lxc list local: user.lab-automation.component=landscape-training -c n -f csv
    } | awk 'NF && !seen[$0]++'
}

landscape_install() {
    local ip release client pro missing_pro=0 rc=0 already_configured=false
    local -a clients=() releases=()
    if [[ ! -f "$LANDSCAPE_SETTINGS" ]] && landscape_lxc info "local:${LANDSCAPE_VM}" >/dev/null 2>&1; then
        log_warn "The Landscape instance exists but saved settings are missing; refusing to replace its credentials."
        return 1
    fi
    landscape_validate_sizing || return 1
    [[ -f "$LANDSCAPE_SETTINGS" ]] && already_configured=true
    landscape_read_profile || rc=$?
    if (( rc == 2 )); then
        return 0
    fi
    (( rc == 0 )) || return 1
    if [[ "$already_configured" == "true" ]]; then
        log_info "Using saved Landscape profile: ${LANDSCAPE_PROFILE} (destroy from menu 13 to switch profiles)."
    fi
    landscape_prepare_settings || return 1
    # shellcheck source=/dev/null
    source "$LANDSCAPE_SETTINGS"
    PROFILE="${PROFILE:-${LANDSCAPE_PROFILE:-demo}}"
    if [[ "$PROFILE" == "training" ]]; then
        landscape_ensure_instance "$LANDSCAPE_VM" server "$LANDSCAPE_VM_IMAGE" || return 1
        ip="$(landscape_ip "$LANDSCAPE_VM")" || return 1
        if ! landscape_run_setup "$ip"; then
            log_warn "Fix the reported problem and rerun menu 10; existing resources are kept."
            return 1
        fi
        landscape_check_web "$ip" || return 1
        landscape_write_training_files "$ip" || return 1
        log_success "Landscape ${LANDSCAPE_RELEASE} training server is ready."
        print_section "Landscape training"
        ui_card_open "Landscape ${LANDSCAPE_RELEASE}" "training · RUNNING"
        ui_card_kv "URL" "https://${ip}/"
        ui_card_kv "Certificate" "self-signed (accept in browser)"
        ui_card_kv "Login" "${ADMIN_EMAIL} / ${ADMIN_PASSWORD}"
        ui_card_kv "Server IP" "$ip"
        ui_card_kv "Client approval" "automatic (with registration key)"
        ui_card_kv "Demo clients" "0 (participants register their own nodes)"
        ui_card_kv "Register script" "$(lab_display_path "$LANDSCAPE_REGISTER_SCRIPT")"
        ui_card_kv "Server CA" "$(lab_display_path "$LANDSCAPE_CA_FILE")"
        ui_card_kv "Participant guide" "$(lab_display_path "$LANDSCAPE_PARTICIPANT_GUIDE")"
        ui_card_kv "Access" "IP URL directly; remote browsers need VPN/tunnel"
        ui_card_close
        print_remote_tunnel_hint
        return 0
    fi
    landscape_read_pro_token
    landscape_ensure_instance "$LANDSCAPE_VM" server "$LANDSCAPE_VM_IMAGE" || return 1
    # One client per Ubuntu release gives the demo a mixed inventory. Clients boot while the server installs.
    IFS=, read -r -a releases <<< "$LANDSCAPE_CLIENT_RELEASES"
    for release in "${releases[@]}"; do
        client="${LANDSCAPE_CLIENT_PREFIX}-${release//./}"
        landscape_ensure_instance "$client" client "ubuntu:${release}" || return 1
        clients+=("$client")
    done
    ip="$(landscape_ip "$LANDSCAPE_VM")" || return 1
    if ! landscape_run_setup "$ip"; then
        log_warn "Fix the reported problem and rerun menu 10; existing resources are kept."
        return 1
    fi
    landscape_check_web "$ip" || return 1
    for client in "${clients[@]}"; do
        log_info "Registering ${client}"
        landscape_setup_client "$ip" "$client" || return 1
    done
    log_success "Landscape ${LANDSCAPE_RELEASE} demo is ready."
    print_section "Landscape demo"
    ui_card_open "Landscape ${LANDSCAPE_RELEASE}" "demo · RUNNING"
    ui_card_kv "URL" "https://${ip}/"
    ui_card_kv "Certificate" "self-signed (accept in browser)"
    ui_card_kv "Login" "${ADMIN_EMAIL} / ${ADMIN_PASSWORD}"
    ui_card_kv "Server IP" "$ip"
    ui_card_kv "Access" "IP URL directly; remote browsers need VPN/tunnel"
    ui_card_kv "Registered clients" "${clients[*]}"
    for client in "${clients[@]}"; do
        pro="$(landscape_pro "$client" 2>/dev/null)" || pro="status unknown"
        [[ "$pro" == "not attached" ]] && missing_pro=1
        ui_card_kv "Pro ${client}" "$pro"
    done
    if [[ -z "${LANDSCAPE_PRO_TOKEN:-}" ]] && (( missing_pro )); then
        ui_card_kv "Ubuntu Pro" "no token entered; rerun menu 10 to attach clients"
    fi
    ui_card_close
    print_remote_tunnel_hint
}

landscape_destroy() {
    local instances instance profile=""
    profile="$(landscape_saved_profile)"
    instances="$(landscape_instances)" || {
        log_warn "Could not list Landscape ${profile:-demo} instances; nothing was removed."
        return 1
    }
    for instance in $instances; do
        if [[ "$profile" != "training" ]]; then
            # Detach first so deleted demo machines do not keep using Pro token seats.
            case "$(landscape_pro "$instance" detach 2>/dev/null)" in
                detached) log_info "Ubuntu Pro detached from ${instance}." ;;
                "not attached") ;;
                *) log_warn "Could not check Ubuntu Pro on ${instance}; if it was attached, remove it at https://ubuntu.com/pro/dashboard." ;;
            esac
        fi
        landscape_lxc delete --force "local:${instance}" || return 1
    done
    rm -f -- "$LANDSCAPE_SETTINGS" "$LANDSCAPE_CA_FILE" "$LANDSCAPE_REGISTER_SCRIPT" \
        "$LANDSCAPE_PARTICIPANT_GUIDE" "${LANDSCAPE_STATE_DIR}/setup.log" || return 1
    if [[ "$profile" == "training" ]]; then
        log_success "Landscape training removed."
    else
        log_success "Landscape demo removed."
    fi
}
