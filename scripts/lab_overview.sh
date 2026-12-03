#!/bin/bash
# Lab overview for the instructor: the Cluster Manager service, the instructor demos and every lab
# (MicroCloud, K8s Snap, K8s Juju) with nodes, state and addresses on screen, plus a CSV with the same data.
# Sourced by orchestrate.sh (uses its helpers) or run directly: ./scripts/lab_overview.sh

LAB_OVERVIEW_DIR="${LAB_OUTPUT_DIR:-${SCRIPT_DIR:-.}/output}/instructor"

lab_overview_field() {
    ui_card_kv "$1" "$2"
}

lab_overview_sub_field() {
    ui_card_sub_kv "$1" "$2"
}

lab_overview_not_installed_summary() {
    local -a items=("$@")
    local line="" item="" first=1 max_val_len=53
    (( ${#items[@]} > 0 )) || return 0

    for item in "${items[@]}"; do
        if [[ -z "$line" ]]; then
            line="$item"
        elif (( ${#line} + 3 + ${#item} <= max_val_len )); then
            line+=" · ${item}"
        else
            if (( first == 1 )); then
                if ui_tty; then
                    printf '\n  %b%-18s %s%b\n' "$DIM" "Not installed" "$line" "$NC"
                else
                    printf '\n  %-18s %s\n' "Not installed" "$line"
                fi
                first=0
            else
                if ui_tty; then
                    printf '  %b%-18s %s%b\n' "$DIM" "" "$line" "$NC"
                else
                    printf '  %-18s %s\n' "" "$line"
                fi
            fi
            line="$item"
        fi
    done

    if [[ -n "$line" ]]; then
        if (( first == 1 )); then
            if ui_tty; then
                printf '\n  %b%-18s %s%b\n' "$DIM" "Not installed" "$line" "$NC"
            else
                printf '\n  %-18s %s\n' "Not installed" "$line"
            fi
        else
            if ui_tty; then
                printf '  %b%-18s %s%b\n' "$DIM" "" "$line" "$NC"
            else
                printf '  %-18s %s\n' "" "$line"
            fi
        fi
    fi
}

# Prints "<lab> <workspace> <scenario> <mode>" for every lab, in natural order of the lab name.
lab_overview_list_labs() {
    local workspace="" metadata="" lab="" scenario="" mode=""
    while IFS= read -r workspace; do
        workspace="${workspace//[* ]/}"
        [[ -z "$workspace" || "$workspace" == "default" ]] && continue
        metadata="$(parse_workspace_metadata "$workspace" 2>/dev/null)" || continue
        read -r lab scenario mode <<< "$metadata"
        echo "${lab} ${workspace} ${scenario} ${mode}"
    done < <(tofu workspace list 2>/dev/null) | sort -V
}

# Prints "<short node name>|<status>|<ip>" for the nodes of a lab. The management address is taken from
# enp5s0 when present, otherwise from the first interface with a global IPv4 address.
lab_overview_nodes() {
    local prefix="$1"
    lxc list --format json 2>/dev/null | python3 -c '
import json, re, sys
prefix = sys.argv[1]
def key(name):
    return [int(part) if part.isdigit() else part for part in re.split(r"(\d+)", name)]
rows = []
for instance in json.load(sys.stdin):
    name = instance["name"]
    if not name.startswith(prefix):
        continue
    addresses = {}
    for interface, data in ((instance.get("state") or {}).get("network") or {}).items():
        for address in data.get("addresses", []):
            if address.get("family") == "inet" and address.get("scope") == "global":
                addresses.setdefault(interface, address["address"])
    ip = addresses.get("enp5s0") or (addresses[sorted(addresses)[0]] if addresses else "-")
    rows.append((name[len(prefix):], instance.get("status", "-"), ip))
for name, status, ip in sorted(rows, key=lambda row: key(row[0])):
    print(f"{name}|{status}|{ip}")
' "$prefix"
}

lab_overview_cluster_manager() {
    local state_dir="${CM_STATE_DIR:-$HOME/.local/state/lab-automation/cluster-manager}"
    local csv="${state_dir}/participant-access.csv" settings="${state_dir}/settings.env"
    local vm_state="" cm_url="" kc_url="" accounts="" profile_lbl=""

    vm_state="$(lxc --project default list "local:${CM_VM:-lab-cluster-manager}" --format csv -c s 2>/dev/null | head -n 1)"
    if [[ -f "$csv" && -f "$settings" ]]; then
        [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]] && LAB_OVERVIEW_INSTALLED_SVCS+=("Cluster Manager")
        accounts="$(( $(wc -l < "$csv") - 1 ))"
        profile_lbl="$( (( accounts == 0 )) && echo "demo" || echo "training" )"
        if (( accounts > 0 )); then
            IFS=, read -r _ _ cm_url kc_url < <(sed -n 2p "$csv") || true
        fi
        ui_card_open "Cluster Manager" "${profile_lbl} · ${vm_state:-missing}"
        (
            # shellcheck source=/dev/null
            source "$settings"
            [[ -n "$cm_url" ]] || cm_url="https://${SUBNET_PREFIX}.220"
            [[ -n "$kc_url" ]] || kc_url="http://${SUBNET_PREFIX}.210:8080"
            lab_overview_field "VM state" "${vm_state:-missing}"
            lab_overview_field "Web UI" "$cm_url"
            lab_overview_field "Username" "instructor"
            lab_overview_field "Password" "$INSTRUCTOR_PASSWORD"
            lab_overview_field "Keycloak" "${kc_url}/admin/"
            lab_overview_field "Keycloak user" "lab-admin"
            lab_overview_field "Keycloak password" "$KEYCLOAK_ADMIN_PASSWORD"
            if (( accounts == 0 )); then
                lab_overview_field "Accounts" "demo profile (instructor only)"
            else
                lab_overview_field "Accounts" "${accounts} participant accounts"
                lab_overview_field "Participant logins" "menu 9 > Show access"
            fi
        )
        ui_card_close
    elif [[ -n "$vm_state" ]]; then
        [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]] && LAB_OVERVIEW_INSTALLED_SVCS+=("Cluster Manager")
        ui_card_open "Cluster Manager" "setup incomplete · ${vm_state}"
        lab_overview_field "VM state" "$vm_state"
        lab_overview_field "Setup" "installation not finished"
        lab_overview_field "Next step" "menu 9 > Install / resume"
        ui_card_close
    elif [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]]; then
        LAB_OVERVIEW_UNINSTALLED_SVCS+=("Cluster Manager (menu 9)")
    else
        printf '  %-18s %s\n' "Cluster Manager" "not installed (menu 9)"
    fi
}

lab_overview_landscape() {
    local state ip clients profile="" badge_mode=""
    state="$(landscape_status "$LANDSCAPE_VM")" || return 1
    profile="$(landscape_saved_profile 2>/dev/null || true)"
    if [[ -z "$state" ]]; then
        if [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]]; then
            LAB_OVERVIEW_UNINSTALLED_SVCS+=("Landscape (menu 10)")
        else
            printf '  %-18s %s\n' "Landscape" "not installed (menu 10)"
        fi
        return 0
    fi
    [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]] && LAB_OVERVIEW_INSTALLED_SVCS+=("Landscape")
    badge_mode="$( [[ "$profile" == "training" ]] && echo "training" || echo "demo" )"
    ui_card_open "Landscape ${badge_mode}" "${state}"
    lab_overview_field "VM" "$LANDSCAPE_VM"
    lab_overview_field "VM state" "$state"
    if [[ "$state" == "RUNNING" ]]; then
        ip="$(landscape_ip "$LANDSCAPE_VM")" || return 1
        lab_overview_field "Web UI" "https://${ip}/"
        lab_overview_field "Certificate" "self-signed"
    fi
    if [[ -f "$LANDSCAPE_SETTINGS" ]]; then
        (
            # shellcheck source=/dev/null
            source "$LANDSCAPE_SETTINGS"
            lab_overview_field "Username" "$ADMIN_EMAIL"
            lab_overview_field "Password" "$ADMIN_PASSWORD"
        )
    fi
    if [[ "$profile" == "training" ]]; then
        lab_overview_field "Client approval" "automatic (with registration key)"
        lab_overview_field "Participant files" "$(lab_display_path "$(dirname "$LANDSCAPE_PARTICIPANT_GUIDE")")/"
    else
        clients="$(landscape_instances | grep -c "^${LANDSCAPE_CLIENT_PREFIX}-")" || :
        lab_overview_field "Demo clients" "${clients:-0} container(s)"
    fi
    ui_card_close
}

lab_overview_cos() {
    local state profile="" badge_mode=""
    state="$(cos_lxc list "local:${COS_VM}" -c s -f csv 2>/dev/null | head -n 1)"
    if [[ -f "$COS_ACCESS" ]]; then
        profile="$(
            # shellcheck source=/dev/null
            source "$COS_ACCESS"
            echo "${PROFILE:-}"
        )"
    fi
    [[ -n "$profile" ]] || profile="$(cos_saved_profile 2>/dev/null || true)"
    badge_mode="$( [[ "$profile" == "training" ]] && echo "training" || echo "demo" )"
    if [[ -f "$COS_ACCESS" ]]; then
        [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]] && LAB_OVERVIEW_INSTALLED_SVCS+=("COS Lite")
        ui_card_open "COS Lite ${badge_mode}" "${state:-missing}"
        (
            # shellcheck source=/dev/null
            source "$COS_ACCESS"
            lab_overview_field "VM state" "${state:-missing}"
            lab_overview_field "Catalogue" "http://${COS_IP}/cos-catalogue"
            lab_overview_field "Grafana" "http://${COS_IP}/cos-grafana"
            lab_overview_field "Username" "admin"
            lab_overview_field "Password" "$GRAFANA_PASSWORD"
            if [[ "${PROFILE:-$profile}" == "training" ]]; then
                lab_overview_field "Viewer user" "${TRAINING_USER:-training}"
                lab_overview_field "Viewer password" "${TRAINING_PASSWORD:-}"
                lab_overview_field "Node dashboard" "http://${COS_IP}${DASHBOARD_PATH}"
                lab_overview_field "Remote write" "${PROM_REMOTE_WRITE_URL:-http://${COS_IP}/cos-prometheus-0/api/v1/write}"
            else
                lab_overview_field "LXD dashboard" "http://${COS_IP}${DASHBOARD_PATH}"
            fi
        )
        ui_card_close
    elif [[ -n "$state" ]]; then
        [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]] && LAB_OVERVIEW_INSTALLED_SVCS+=("COS Lite")
        ui_card_open "COS Lite ${badge_mode}" "setup incomplete · ${state}"
        lab_overview_field "VM state" "$state"
        lab_overview_field "Setup" "installation not finished"
        lab_overview_field "Next step" "rerun menu 11"
        ui_card_close
    elif [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]]; then
        LAB_OVERVIEW_UNINSTALLED_SVCS+=("COS Lite (menu 11)")
    else
        printf '  %-18s %s\n' "COS Lite" "not installed (menu 11)"
    fi
}

lab_overview_maas() {
    local state profile="" badge_mode=""
    state="$(maas_lxc list "local:^${MAAS_VM}\$" -c s -f csv 2>/dev/null | head -n 1)"
    if [[ -f "$MAAS_ACCESS" ]]; then
        profile="$(
            # shellcheck source=/dev/null
            source "$MAAS_ACCESS"
            echo "${PROFILE:-}"
        )"
    fi
    [[ -n "$profile" ]] || profile="$(maas_saved_profile 2>/dev/null || true)"
    badge_mode="$( [[ "$profile" == "training" ]] && echo "training" || echo "demo" )"
    if [[ -f "$MAAS_ACCESS" && -f "$MAAS_SETTINGS" ]]; then
        [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]] && LAB_OVERVIEW_INSTALLED_SVCS+=("MAAS")
        ui_card_open "MAAS ${badge_mode}" "${state:-missing}"
        (
            # shellcheck source=/dev/null
            source "$MAAS_SETTINGS"
            # shellcheck source=/dev/null
            source "$MAAS_ACCESS"
            lab_overview_field "VM state" "${state:-missing}"
            lab_overview_field "Web UI" "http://${MAAS_IP}:${MAAS_WEB_PORT}/MAAS"
            lab_overview_field "Username" "admin"
            lab_overview_field "Password" "$ADMIN_PASSWORD"
            lab_overview_field "Version" "MAAS ${MAAS_VERSION}"
            if [[ "${PROFILE:-$profile}" == "training" ]]; then
                lab_overview_field "Machines" "${TARGET_COUNT:-$MAAS_TARGET_COUNT} (isolated pools)"
                lab_overview_field "Participant files" "$(lab_display_path "$(dirname "$MAAS_PARTICIPANT_GUIDE")")/"
            fi
        )
        ui_card_close
    elif [[ -n "$state" ]]; then
        [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]] && LAB_OVERVIEW_INSTALLED_SVCS+=("MAAS")
        ui_card_open "MAAS ${badge_mode}" "setup incomplete · ${state}"
        lab_overview_field "VM state" "$state"
        lab_overview_field "Setup" "installation not finished"
        lab_overview_field "Next step" "rerun menu 12"
        ui_card_close
    elif [[ "${LAB_OVERVIEW_COLLECT_UNINSTALLED:-0}" == "1" ]]; then
        LAB_OVERVIEW_UNINSTALLED_SVCS+=("MAAS (menu 12)")
    else
        printf '  %-18s %s\n' "MAAS" "not installed (menu 12)"
    fi
}

lab_overview() {
    local labs=() entry="" lab="" workspace="" scenario="" mode="" kind=""
    local microcloud_labs=() partner="" i=0
    local nodes=() node_line="" node="" status="" ip="" ips=""
    local uplink="" gateway="" range="" routes="" dns=""
    local csv="${LAB_OVERVIEW_DIR}/all-labs.csv"
    local svc_tmp="" running_labs=0 stopped_labs=0 node_run=0 node_tot=0
    local lab_badge="" svc_summary="" labs_summary="" border_prefix="│"
    local -a cached_nodes=()
    declare -A partners=()
    LAB_OVERVIEW_INSTALLED_SVCS=()
    LAB_OVERVIEW_UNINSTALLED_SVCS=()

    ui_tty && border_prefix="${CYAN}│${NC}"
    mapfile -t labs < <(lab_overview_list_labs)

    # Consecutive MicroCloud training labs form a DR pair (01-02, 03-04, ...); a last odd lab is paired with the instructor.
    for entry in "${labs[@]}"; do
        read -r lab workspace scenario mode <<< "$entry"
        [[ "$scenario" == "microcloud" && "$mode" == "training" ]] && microcloud_labs+=("$lab")
    done
    for i in "${!microcloud_labs[@]}"; do
        if (( i % 2 == 0 )); then
            partners["${microcloud_labs[$i]}"]="${microcloud_labs[$((i + 1))]:-instructor}"
        else
            partners["${microcloud_labs[$i]}"]="${microcloud_labs[$((i - 1))]}"
        fi
    done

    for i in "${!labs[@]}"; do
        read -r lab workspace scenario mode <<< "${labs[$i]}"
        cached_nodes[i]="$(lab_overview_nodes "${workspace//_/-}-")"
        node_run=0
        if [[ -n "${cached_nodes[$i]}" ]]; then
            while IFS='|' read -r _ status _; do
                [[ "${status^^}" == "RUNNING" ]] && node_run=$((node_run + 1))
            done <<< "${cached_nodes[$i]}"
        fi
        if (( node_run > 0 )); then
            running_labs=$((running_labs + 1))
        else
            stopped_labs=$((stopped_labs + 1))
        fi
    done

    svc_tmp="$(mktemp)"
    LAB_OVERVIEW_COLLECT_UNINSTALLED=1
    exec 3>&1 1>"$svc_tmp"
    lab_overview_cluster_manager
    if ! lab_overview_landscape; then
        exec 1>&3 3>&-
        LAB_OVERVIEW_COLLECT_UNINSTALLED=0
        rm -f -- "$svc_tmp"
        return 1
    fi
    lab_overview_cos
    lab_overview_maas
    exec 1>&3 3>&-
    LAB_OVERVIEW_COLLECT_UNINSTALLED=0

    umask 077
    mkdir -p "$LAB_OVERVIEW_DIR"
    chmod 700 "$LAB_OVERVIEW_DIR"
    echo '"type","lab","dr_partner","node_ips","uplink_gateway","uplink_first","uplink_last","uplink_dns","forward_routes"' > "$csv"

    if (( ${#labs[@]} == 0 )); then
        labs_summary="0"
    else
        labs_summary="${#labs[@]} (${running_labs} running, ${stopped_labs} stopped)"
    fi
    if (( ${#LAB_OVERVIEW_INSTALLED_SVCS[@]} == 0 )); then
        svc_summary="0 / 4 (none)"
    elif (( ${#LAB_OVERVIEW_INSTALLED_SVCS[@]} == 4 )); then
        svc_summary="4 / 4 (all installed)"
    else
        printf -v svc_summary '%s, ' "${LAB_OVERVIEW_INSTALLED_SVCS[@]}"
        svc_summary="${#LAB_OVERVIEW_INSTALLED_SVCS[@]} / 4 (${svc_summary%, })"
    fi

    print_section "Lab Overview"
    print_kv "Participant labs" "$labs_summary"
    print_kv "Shared & demo services" "$svc_summary"

    print_section "Instructor services"
    cat "$svc_tmp"
    rm -f -- "$svc_tmp"
    if (( ${#LAB_OVERVIEW_UNINSTALLED_SVCS[@]} > 0 )); then
        lab_overview_not_installed_summary "${LAB_OVERVIEW_UNINSTALLED_SVCS[@]}"
    fi

    print_section "Participant labs (${#labs[@]})"
    if [[ ${#labs[@]} -eq 0 ]]; then
        echo "  No participant labs found."
    fi

    for i in "${!labs[@]}"; do
        read -r lab workspace scenario mode <<< "${labs[$i]}"
        case "$scenario" in
            microcloud) kind="MicroCloud" ;;
            k8s-snap) kind="K8s Snap" ;;
            k8s-juju) kind="K8s Juju" ;;
            *) kind="$scenario" ;;
        esac
        [[ "$mode" == "training" ]] && kind="${kind} training"
        partner="${partners[$lab]:-}"

        nodes=()
        if [[ -n "${cached_nodes[$i]}" ]]; then
            mapfile -t nodes <<< "${cached_nodes[$i]}"
        fi
        ips=""
        node_tot=${#nodes[@]}
        node_run=0
        for node_line in "${nodes[@]}"; do
            IFS='|' read -r _ status ip <<< "$node_line"
            ips+="${ip} "
            [[ "${status^^}" == "RUNNING" ]] && node_run=$((node_run + 1))
        done

        if (( node_tot == 0 )); then
            lab_badge="${kind} · no VMs"
        elif (( node_run == 0 )); then
            lab_badge="${kind} · 0/${node_tot} Running (Stopped)"
        else
            lab_badge="${kind} · ${node_run}/${node_tot} Running"
        fi

        ui_card_open "$lab" "$lab_badge"
        if [[ -n "$partner" ]]; then
            lab_overview_field "DR partner" "$partner"
            ui_card_blank
        fi
        ui_card_sub "Nodes"
        if [[ ${#nodes[@]} -gt 0 ]]; then
            if ui_tty; then
                printf '  %b    %b%-16s %-12s %s%b\n' "$border_prefix" "$DIM" "NODE" "STATE" "MANAGEMENT IP" "$NC"
            else
                printf '  │    %-16s %-12s %s\n' "NODE" "STATE" "MANAGEMENT IP"
            fi
            for node_line in "${nodes[@]}"; do
                IFS='|' read -r node status ip <<< "$node_line"
                if ui_tty; then
                    printf '  %b    %-16s ' "$border_prefix" "$node"
                else
                    printf '  │    %-16s ' "$node"
                fi
                ui_format_state "$status" 12
                printf ' %s\n' "$ip"
            done
        else
            if ui_tty; then
                printf '  %b    %bno nodes found%b\n' "$border_prefix" "$DIM" "$NC"
            else
                printf '  │    no nodes found\n'
            fi
        fi

        gateway="" range="" routes=""
        if [[ "$scenario" == "microcloud" ]]; then
            uplink="$(get_microcloud_uplink_cidr "$workspace")"
            if [[ "$uplink" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
                gateway="$(microcloud_uplink_gateway "$uplink")"
                range="$(microcloud_uplink_ovn_range "$uplink")"
                routes="$(microcloud_uplink_forward_routes "$uplink")"
                ui_card_blank
                ui_card_sub "OVN uplink (microcloud init)"
                lab_overview_sub_field "Gateway" "$gateway"
                lab_overview_sub_field "Address range" "$range"
                lab_overview_sub_field "DNS" "$MICROCLOUD_UPLINK_DNS"
                ui_card_blank
                ui_card_sub "Network forwards (after init)"
                lab_overview_sub_field "UPLINK ipv4.routes" "$routes"
            fi
        fi
        ui_card_close

        dns=""
        [[ -n "$gateway" ]] && dns="$MICROCLOUD_UPLINK_DNS"
        printf '"%s","%s","%s","%s","%s","%s","%s","%s","%s"\n' \
            "$kind" "$lab" "$partner" "${ips% }" "$gateway" "${range%-*}" "${range#*-}" "$dns" "$routes" >> "$csv"
    done
    chmod 600 "$csv"

    print_section "Export"
    print_kv "CSV (all labs)" "$(lab_display_path "$csv")"
    if [[ -d "${TRAINING_CARDS_DIR:-}" ]] && compgen -G "${TRAINING_CARDS_DIR}/*.txt" >/dev/null; then
        print_kv "Access cards" "$(lab_display_path "$TRAINING_CARDS_DIR")"
    fi
    local kits_dir=""
    kits_dir="$(tb_kits_dir 2>/dev/null || true)"
    if [[ -n "$kits_dir" && -d "$kits_dir" ]] && compgen -G "${kits_dir}/*-kit.zip" >/dev/null; then
        print_kv "Participant kits" "$(lab_display_path "$kits_dir")"
    fi
    print_remote_tunnel_hint
}

# Runs a Python probe inside a running lab VM; piped through cat to avoid snap lxc SIGPIPE.
lab_progress_exec() {
    lxc exec "local:$1" -- python3 -c "$2" </dev/null 2>/dev/null | cat
}

LAB_PROGRESS_PRO_PY='
import json, shutil, subprocess, sys
if shutil.which("pro") is None:
    print("unknown")
    sys.exit(0)
try:
    p = subprocess.run(["pro", "api", "u.pro.status.is_attached.v1"], capture_output=True, text=True, timeout=8)
    if p.returncode != 0:
        print("unknown")
    else:
        attached = bool(json.loads(p.stdout)["data"]["attributes"]["is_attached"])
        print("attached" if attached else "detached")
except Exception:
    print("unknown")
'

LAB_PROGRESS_MC_PY='
import json, shutil, subprocess, sys
def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=8)
if shutil.which("microcloud") is None and run(["snap", "list", "microcloud"]).returncode != 0:
    print("0|not installed|awaiting Lab 1|none|none")
    sys.exit(0)
cl = run(["lxc", "cluster", "list", "--format", "json"])
if cl.returncode != 0:
    print("0|snaps only|awaiting init|none|none")
    sys.exit(0)
try:
    members = json.loads(cl.stdout)
except Exception:
    members = []
if not members:
    print("0|snaps only|awaiting init|none|none")
    sys.exit(0)
online = sum(1 for m in members if str(m.get("status", "")).upper() == "ONLINE")
total = len(members)
healthy = 1 if online == total and total >= 3 else 0
state_lbl = "ONLINE" if online == total else "DEGRADED"
cluster_str = f"{state_lbl} ({online}/{total} mbr)"

up = run(["lxc", "network", "show", "UPLINK"])
if up.returncode != 0:
    ovn_str = "no UPLINK"
elif "ipv4.routes:" in up.stdout:
    ovn_str = "UPLINK+fwd"
else:
    ovn_str = "UPLINK"

inst_out = run(["lxc", "list", "--all-projects", "--format", "json"])
inst_cnt = 0
if inst_out.returncode == 0:
    try:
        inst_cnt = len(json.loads(inst_out.stdout))
    except Exception:
        inst_cnt = 0

dr_status = "none"
lk_out = run(["lxc", "cluster", "link", "list", "--format", "json"])
if lk_out.returncode == 0 and lk_out.stdout.strip():
    try:
        links = json.loads(lk_out.stdout) or []
        if links:
            used = " ".join(" ".join(l.get("used_by") or []) for l in links)
            dr_status = "replicator" if "/replicators/" in used else "linked"
    except Exception:
        pass

cm_status = "none"
cm_out = run(["microcloud", "cluster-manager", "show"])
if cm_out.returncode == 0 and "addresses:" in cm_out.stdout and "\n- " in cm_out.stdout:
    cm_status = "enrolled"

tags = []
if dr_status != "none":
    tags.append("DR")
if cm_status == "enrolled":
    tags.append("CM")
if tags:
    short_ovn = "UPL+fwd" if ovn_str == "UPLINK+fwd" else ("UPL" if ovn_str == "UPLINK" else "noUPL")
    detail_str = f"{short_ovn},{inst_cnt}i,{"+".join(tags)}"
else:
    detail_str = f"{ovn_str}, {inst_cnt} inst"
print(f"{healthy}|{cluster_str}|{detail_str}|{dr_status}|{cm_status}")
'

LAB_PROGRESS_K8S_SNAP_PY='
import shutil, subprocess, sys
def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=8)
if shutil.which("k8s") is None and run(["snap", "list", "k8s"]).returncode != 0:
    print("0|not installed|awaiting setup")
    sys.exit(0)
nd = run(["k8s", "kubectl", "get", "nodes", "--no-headers"])
if nd.returncode != 0 or not nd.stdout.strip():
    print("0|snap installed|awaiting bootstrap")
    sys.exit(0)
lines = [l for l in nd.stdout.splitlines() if l.strip()]
ready = sum(1 for l in lines if len(l.split()) >= 2 and l.split()[1] == "Ready")
total = len(lines)
healthy = 1 if ready == total and total >= 1 else 0
state_lbl = "Ready" if ready == total else "NotReady"
pods = run(["k8s", "kubectl", "get", "pods", "-n", "default", "--no-headers"])
pod_cnt = len([l for l in pods.stdout.splitlines() if l.strip()]) if pods.returncode == 0 else 0
print(f"{healthy}|{state_lbl} ({ready}/{total} nodes)|{pod_cnt} default pods")
'

LAB_PROGRESS_K8S_JUJU_PY='
import json, shutil, subprocess, sys
def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=8)
if shutil.which("juju") is None and run(["snap", "list", "juju"]).returncode != 0:
    print("0|not installed|awaiting setup")
    sys.exit(0)
st = run(["sudo", "-u", "ubuntu", "-H", "juju", "status", "-m", "lab-controller:k8s-lab", "--format", "json"])
if st.returncode != 0 or not st.stdout.strip():
    print("0|juju installed|awaiting model")
    sys.exit(0)
try:
    apps = json.loads(st.stdout).get("applications") or {}
except Exception:
    apps = {}
if "k8s" not in apps:
    print("0|model ready|awaiting deploy")
    sys.exit(0)
cp_units = len((apps.get("k8s") or {}).get("units") or {})
wk_units = len((apps.get("k8s-worker") or {}).get("units") or {})
app_state = ((apps.get("k8s") or {}).get("application-status") or {}).get("current", "unknown")
healthy = 1 if app_state == "active" and cp_units >= 1 else 0
print(f"{healthy}|{app_state} ({cp_units}cp+{wk_units}w)|juju k8s-lab")
'

lab_probe_single_student() {
    local lab="$1" workspace="$2" scenario="$3" mode="$4"
    local lxd_prefix="${workspace//_/-}-"
    local nodes=() node_line="" short_node="" status="" probe_target=""
    local total_vms=0 running_vms=0 vm_col="" kind_col=""
    local pro_attached=0 pro_checked=0 pro_res="" pro_col="-"
    local probe_out="" healthy=0 cluster_col="-" detail_col="-" dr_col="-" cm_col="-"

    case "${scenario}:${mode}" in
        microcloud:training) kind_col="MC training" ;;
        microcloud:*)        kind_col="MicroCloud" ;;
        k8s-snap:training)   kind_col="K8s Snap trn" ;;
        k8s-snap:*)          kind_col="K8s Snap" ;;
        k8s-juju:training)   kind_col="K8s Juju trn" ;;
        k8s-juju:*)          kind_col="K8s Juju" ;;
        *)                   kind_col="$scenario" ;;
    esac

    mapfile -t nodes < <(lab_overview_nodes "$lxd_prefix")
    for node_line in "${nodes[@]}"; do
        IFS='|' read -r short_node status _ <<< "$node_line"
        [[ -n "$short_node" ]] || continue
        total_vms=$((total_vms + 1))
        if [[ "${status^^}" == "RUNNING" ]]; then
            running_vms=$((running_vms + 1))
            if [[ -z "$probe_target" ]]; then
                probe_target="${lxd_prefix}${short_node}"
            fi
            if [[ "$scenario" == "k8s-juju" && "$short_node" == "ctrl" ]]; then
                probe_target="${lxd_prefix}${short_node}"
            elif [[ "$scenario" == "k8s-snap" && "$short_node" == cp-* && "$probe_target" != *-cp-* ]]; then
                probe_target="${lxd_prefix}${short_node}"
            fi
        fi
    done

    if (( total_vms == 0 )); then
        printf '%s|%s|0/0 none|0|no VMs|-|-|-|0|-\n' "$lab" "$kind_col"
        return 0
    fi
    if (( running_vms == 0 )); then
        printf '%s|%s|0/%d off|0|stopped|-|-|-|0|-\n' "$lab" "$kind_col" "$total_vms"
        return 0
    fi

    if (( running_vms == total_vms )); then
        vm_col="${running_vms}/${total_vms} up"
    else
        vm_col="${running_vms}/${total_vms} part"
    fi

    for node_line in "${nodes[@]}"; do
        IFS='|' read -r short_node status _ <<< "$node_line"
        [[ "${status^^}" == "RUNNING" ]] || continue
        pro_res="$(lab_progress_exec "${lxd_prefix}${short_node}" "$LAB_PROGRESS_PRO_PY" || true)"
        case "$pro_res" in
            attached)
                pro_attached=$((pro_attached + 1))
                pro_checked=$((pro_checked + 1))
                ;;
            detached)
                pro_checked=$((pro_checked + 1))
                ;;
        esac
    done
    if (( pro_checked > 0 )); then
        if (( pro_attached > 0 )); then
            pro_col="${pro_attached}/${running_vms} attach"
        else
            pro_col="0/${running_vms} detach"
        fi
    fi

    case "$scenario" in
        microcloud)
            probe_out="$(lab_progress_exec "$probe_target" "$LAB_PROGRESS_MC_PY" || true)"
            ;;
        k8s-snap)
            probe_out="$(lab_progress_exec "$probe_target" "$LAB_PROGRESS_K8S_SNAP_PY" || true)"
            ;;
        k8s-juju)
            if [[ "$probe_target" == *-ctrl ]]; then
                probe_out="$(lab_progress_exec "$probe_target" "$LAB_PROGRESS_K8S_JUJU_PY" || true)"
            else
                probe_out="0|ctrl stopped|start ctrl VM"
            fi
            ;;
    esac

    if [[ "$probe_out" == *"|"* ]]; then
        IFS='|' read -r healthy cluster_col detail_col dr_col cm_col <<< "$probe_out"
        [[ -n "$dr_col" ]] || dr_col="-"
        [[ -n "$cm_col" ]] || cm_col="-"
    else
        healthy=0
        cluster_col="agent busy"
        detail_col="retry shortly"
    fi

    printf '%s|%s|%s|%s|%s|%s|%s|%s|%d|%s\n' \
        "$lab" "$kind_col" "$vm_col" "${healthy:-0}" "$cluster_col" "$detail_col" "$dr_col" "$cm_col" "$pro_attached" "$pro_col"
}

lab_student_progress() {
    local labs=() entry="" lab="" workspace="" scenario="" mode=""
    local tmpdir="" idx=0
    local kind_col="" vm_col="" healthy=0 cluster_col="" detail_col="" dr_col="" cm_col="" pro_cnt=0 pro_col=""
    local running_labs=0 stopped_labs=0 healthy_clusters=0 dr_labs=0 cm_labs=0 total_pro_attached=0
    local progress_csv="${LAB_OVERVIEW_DIR}/student-progress.csv"
    local -a rows=()

    umask 077
    mkdir -p "$LAB_OVERVIEW_DIR"
    chmod 700 "$LAB_OVERVIEW_DIR"
    echo '"lab","type","vms","healthy","cluster_health","details","dr_status","cm_status","pro_attached_vms","ubuntu_pro"' > "$progress_csv"
    chmod 600 "$progress_csv"

    mapfile -t labs < <(lab_overview_list_labs)
    print_section "Student Lab Status & Progress"
    if (( ${#labs[@]} == 0 )); then
        echo "  No participant labs found."
        return 0
    fi

    tmpdir="$(mktemp -d)"
    for idx in "${!labs[@]}"; do
        read -r lab workspace scenario mode <<< "${labs[$idx]}"
        (
            lab_probe_single_student "$lab" "$workspace" "$scenario" "$mode" > "${tmpdir}/${idx}"
        ) &
    done
    wait

    for idx in "${!labs[@]}"; do
        [[ -r "${tmpdir}/${idx}" ]] || continue
        IFS= read -r entry < "${tmpdir}/${idx}" || continue
        rows+=("$entry")
        IFS='|' read -r lab kind_col vm_col healthy cluster_col detail_col dr_col cm_col pro_cnt pro_col <<< "$entry"
        if [[ "$vm_col" == *" off" || "$vm_col" == *" none" ]]; then
            stopped_labs=$((stopped_labs + 1))
        else
            running_labs=$((running_labs + 1))
        fi
        (( healthy == 1 )) && healthy_clusters=$((healthy_clusters + 1))
        [[ "$dr_col" != "-" && "$dr_col" != "none" ]] && dr_labs=$((dr_labs + 1))
        [[ "$cm_col" == "enrolled" ]] && cm_labs=$((cm_labs + 1))
        total_pro_attached=$((total_pro_attached + pro_cnt))
        printf '"%s","%s","%s","%s","%s","%s","%s","%s","%s","%s"\n' \
            "$lab" "$kind_col" "$vm_col" "$healthy" "$cluster_col" "$detail_col" "$dr_col" "$cm_col" "$pro_cnt" "$pro_col" >> "$progress_csv"
    done
    rm -rf -- "$tmpdir"

    ui_card_open "Live Classroom Status" "${#labs[@]} labs · ${running_labs} running · ${stopped_labs} stopped"
    if ui_tty; then
        printf '  %b│%b  %b%-11s %-13s %-9s %-20s %-18s %s%b\n' \
            "$CYAN" "$NC" "$DIM" "LAB" "TYPE" "VMS" "CLUSTER / HEALTH" "DETAILS" "UBUNTU PRO" "$NC"
    else
        printf '  │  %-11s %-13s %-9s %-20s %-18s %s\n' \
            "LAB" "TYPE" "VMS" "CLUSTER / HEALTH" "DETAILS" "UBUNTU PRO"
    fi

    for entry in "${rows[@]}"; do
        IFS='|' read -r lab kind_col vm_col healthy cluster_col detail_col dr_col cm_col pro_cnt pro_col <<< "$entry"
        if ui_tty; then
            printf '  %b│%b  %-11s %-13s ' "$CYAN" "$NC" "$lab" "$kind_col"
            ui_format_state "$vm_col" 9
            printf ' '
            ui_format_state "$cluster_col" 20
            printf ' %-18s ' "$detail_col"
            ui_format_state "$pro_col" 0
            printf '\n'
        else
            printf '  │  %-11s %-13s %-9s %-20s %-18s %s\n' \
                "$lab" "$kind_col" "$vm_col" "$cluster_col" "$detail_col" "$pro_col"
        fi
    done
    ui_card_close

    echo ""
    print_kv "Total labs" "${#labs[@]} (${running_labs} running, ${stopped_labs} stopped)"
    print_kv "Healthy clusters" "${healthy_clusters} / ${#labs[@]}"
    if (( dr_labs > 0 || cm_labs > 0 )); then
        print_kv "DR / Cluster Manager" "${dr_labs} DR linked, ${cm_labs} CM enrolled"
    fi
    print_kv "Ubuntu Pro attached VMs" "${total_pro_attached}"
    print_kv "Progress CSV" "$(lab_display_path "$progress_csv")"
}

lab_overview_menu() {
    local reply=""
    print_section "Lab Overview"
    echo "  1) Environment details & access (nodes, OVN uplink values, service logins, CSV)"
    echo "  2) Student lab status & progress (cluster health, joined nodes, OVN, Ubuntu Pro)"
    echo "  3) Show both"
    echo "  0) Back to the main menu"
    echo ""
    while true; do
        read -r -p "Select view [1]: " reply || return 0
        reply="${reply//[[:space:]]/}"
        case "$reply" in
            "" | 1)
                lab_overview
                return $?
                ;;
            2)
                lab_student_progress
                return $?
                ;;
            3)
                lab_overview || return $?
                lab_student_progress
                return $?
                ;;
            0)
                echo "Cancelled."
                return 0
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid overview selection '${reply}'. Enter 1, 2, 3 or 0."
                    return 1
                fi
                echo "Invalid selection. Enter 1, 2, 3 or 0."
                ;;
        esac
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" && -z "${LAB_ORCHESTRATOR_SOURCED:-}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    cd "$SCRIPT_DIR" || exit 1
    # shellcheck source=/dev/null
    source "${SCRIPT_DIR}/orchestrate.sh"
    if [[ "${1:-}" == "--progress" ]]; then
        lab_student_progress
    else
        lab_overview
    fi
fi
