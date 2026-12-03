#!/bin/bash
# Per-lab, prefix-based, and per-service Start / Stop power management (menu 13 > 3).
# Sourced by orchestrate.sh or invoked via ./orchestrate.sh --start / --stop.
# shellcheck disable=SC2034

power_lxc() { lxc --project default "$@" </dev/null; }

# Prints "<name>|<status>" lines for all LXD instances whose name starts with PREFIX.
power_list_prefix_instances() {
    local prefix="$1"
    lxc list "local:^${prefix}" -c ns -f csv 2>/dev/null || true
}

# Formats "RUNNING (3/3)", "STOPPED (0/3)", or "PARTIAL (1/3 running)" from newline-separated "name,STATE".
power_summarize_states() {
    local lines="$1" line="" state="" total=0 running=0
    while IFS=, read -r _ state; do
        [[ -n "$state" ]] || continue
        total=$((total + 1))
        [[ "$state" == "RUNNING" ]] && running=$((running + 1))
    done <<< "$lines"

    if (( total == 0 )); then
        echo "NO VMS (0/0)"
    elif (( running == total )); then
        echo "RUNNING (${running}/${total})"
    elif (( running == 0 )); then
        echo "STOPPED (0/${total})"
    else
        echo "PARTIAL (${running}/${total} up)"
    fi
}

# Collects manageable entries into parallel arrays passed by nameref:
#   kinds:   "workspace" | "cm" | "landscape" | "cos" | "maas"
#   ids:     workspace name or service key
#   labels:  human-readable label
#   states:  formatted state summary
power_collect_environments() {
    local -n out_kinds="$1"
    local -n out_ids="$2"
    local -n out_labels="$3"
    local -n out_states="$4"
    local ws="" lines="" inst="" ls_found="" ls_lines="" ls_state="" profile=""

    out_kinds=()
    out_ids=()
    out_labels=()
    out_states=()

    while IFS= read -r ws; do
        [[ -z "$ws" || "$ws" == "default" ]] && continue
        lines="$(power_list_prefix_instances "${ws//_/-}-")"
        out_kinds+=("workspace")
        out_ids+=("$ws")
        out_labels+=("$ws")
        out_states+=("$(power_summarize_states "$lines")")
    done < <(
        tofu workspace list 2>/dev/null \
            | sed 's/^\*\s*//' \
            | sed 's/^\s*//' \
            | awk 'NF' \
            | grep -v '^default$'
    )

    if cm_installed && power_lxc info "local:${CM_VM}" >/dev/null 2>&1; then
        lines="$(power_lxc list "local:^${CM_VM}$" -c ns -f csv 2>/dev/null || true)"
        out_kinds+=("cm")
        out_ids+=("cluster-manager")
        out_labels+=("Cluster Manager (${CM_VM})")
        out_states+=("$(power_summarize_states "$lines")")
    fi

    ls_found="$(landscape_instances 2>/dev/null || true)"
    if [[ -n "$ls_found" ]]; then
        profile="$(landscape_saved_profile 2>/dev/null || true)"
        [[ "$profile" == "training" ]] || profile="demo"
        ls_lines=""
        for inst in $ls_found; do
            ls_state="$(landscape_status "$inst" 2>/dev/null || true)"
            [[ -n "$ls_state" ]] && ls_lines+="${inst},${ls_state}"$'\n'
        done
        out_kinds+=("landscape")
        out_ids+=("landscape")
        out_labels+=("Landscape ${profile} (${LANDSCAPE_VM})")
        out_states+=("$(power_summarize_states "${ls_lines%$'\n'}")")
    fi

    if cos_installed && power_lxc info "local:${COS_VM}" >/dev/null 2>&1; then
        profile="$(cos_saved_profile 2>/dev/null || true)"
        [[ "$profile" == "training" ]] || profile="demo"
        lines="$(power_lxc list "local:^${COS_VM}$" -c ns -f csv 2>/dev/null || true)"
        out_kinds+=("cos")
        out_ids+=("cos")
        out_labels+=("COS Lite ${profile} (${COS_VM})")
        out_states+=("$(power_summarize_states "$lines")")
    fi

    if maas_installed && power_lxc info "local:${MAAS_VM}" >/dev/null 2>&1; then
        profile="$(maas_saved_profile 2>/dev/null || true)"
        [[ "$profile" == "training" ]] || profile="demo"
        lines="$(power_lxc list "local:^${MAAS_VM}$" -c ns -f csv 2>/dev/null || true)"
        out_kinds+=("maas")
        out_ids+=("maas")
        out_labels+=("MAAS ${profile} (${MAAS_VM})")
        out_states+=("$(power_summarize_states "$lines")")
    fi
}

power_instance_action() {
    local action="$1" inst="$2" current_state="$3"
    if [[ "$action" == "start" ]]; then
        if [[ "$current_state" == "RUNNING" ]]; then
            return 0
        fi
        log_info "Starting ${inst}..."
        lxc start "local:${inst}" </dev/null
    else
        if [[ "$current_state" == "STOPPED" ]]; then
            return 0
        fi
        log_info "Stopping ${inst}..."
        lxc stop --timeout 60 "local:${inst}" </dev/null 2>/dev/null || lxc stop --force "local:${inst}" </dev/null
    fi
}

power_apply_entry() {
    local action="$1" kind="$2" id="$3"
    local lines="" inst="" state="" ls_found=""

    case "$kind" in
        workspace)
            lines="$(power_list_prefix_instances "${id//_/-}-")"
            if [[ -z "$lines" ]]; then
                log_warn "No LXD instances found for ${id}."
                return 0
            fi
            while IFS=, read -r inst state; do
                [[ -n "$inst" ]] || continue
                power_instance_action "$action" "$inst" "$state" || return 1
            done <<< "$lines"
            log_success "${id}: ${action} complete."
            ;;
        cm)
            state="$(power_lxc list "local:^${CM_VM}$" -c s -f csv 2>/dev/null || true)"
            power_instance_action "$action" "$CM_VM" "$state" || return 1
            log_success "Cluster Manager (${CM_VM}): ${action} complete."
            ;;
        landscape)
            ls_found="$(landscape_instances 2>/dev/null || true)"
            # Start server before clients; stop clients before server.
            if [[ "$action" == "start" ]]; then
                for inst in $ls_found; do
                    [[ "$inst" == "$LANDSCAPE_VM" ]] || continue
                    state="$(landscape_status "$inst" 2>/dev/null || true)"
                    power_instance_action "start" "$inst" "$state" || return 1
                done
                for inst in $ls_found; do
                    [[ "$inst" == "$LANDSCAPE_VM" ]] && continue
                    state="$(landscape_status "$inst" 2>/dev/null || true)"
                    power_instance_action "start" "$inst" "$state" || return 1
                done
            else
                for inst in $ls_found; do
                    [[ "$inst" == "$LANDSCAPE_VM" ]] && continue
                    state="$(landscape_status "$inst" 2>/dev/null || true)"
                    power_instance_action "stop" "$inst" "$state" || return 1
                done
                for inst in $ls_found; do
                    [[ "$inst" == "$LANDSCAPE_VM" ]] || continue
                    state="$(landscape_status "$inst" 2>/dev/null || true)"
                    power_instance_action "stop" "$inst" "$state" || return 1
                done
            fi
            log_success "Landscape: ${action} complete."
            ;;
        cos)
            state="$(power_lxc list "local:^${COS_VM}$" -c s -f csv 2>/dev/null || true)"
            power_instance_action "$action" "$COS_VM" "$state" || return 1
            log_success "COS Lite (${COS_VM}): ${action} complete."
            ;;
        maas)
            state="$(power_lxc list "local:^${MAAS_VM}$" -c s -f csv 2>/dev/null || true)"
            power_instance_action "$action" "$MAAS_VM" "$state" || return 1
            log_success "MAAS (${MAAS_VM}): ${action} complete."
            ;;
    esac
}

# Reads desired action ("start" or "stop"); sets POWER_ACTION or returns 1 on cancel/invalid.
power_prompt_action() {
    local target_label="$1" reply=""
    read -r -p "Action for ${target_label} [1=Start, 2=Stop, 0=Cancel]: " reply || return 1
    reply="${reply//[[:space:]]/}"
    case "${reply,,}" in
        1 | start) POWER_ACTION="start"; return 0 ;;
        2 | stop)  POWER_ACTION="stop"; return 0 ;;
        0 | "" | cancel) echo "Cancelled."; return 1 ;;
        *) echo "Invalid action. Enter 1 (Start), 2 (Stop), or 0 (Cancel)."; return 1 ;;
    esac
}

# Non-interactive CLI helper: power_cli_control <start|stop> <all|service|workspace|prefix>
power_cli_control() {
    local action="$1" target="${2:-}"
    local -a kinds=() ids=() labels=() states=() matched_idx=()
    local i=0 ws_prefix=""

    if [[ "$target" == "-h" || "$target" == "--help" ]]; then
        local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
        cat <<EOF
Usage:
  ${cmd} --${action} <target>

Targets:
  <lab_or_prefix>   Lab workspace or name prefix (e.g. student01 or student)
  cluster-manager   Shared Cluster Manager VM
  landscape         Shared Landscape VM (and demo client containers)
  cos               Shared COS Lite VM
  maas              Shared MAAS VM
  all               All installed labs and services in dependency order
EOF
        return 0
    fi

    if [[ -z "$target" ]]; then
        log_warn "--${action} requires a target (<lab_or_prefix>, cluster-manager, landscape, cos, maas, or all)."
        return 1
    fi

    power_collect_environments kinds ids labels states
    if (( ${#ids[@]} == 0 )); then
        log_warn "No installed lab environments or services found."
        return 1
    fi

    if [[ "${target,,}" == "all" ]]; then
        if [[ "$action" == "start" ]]; then
            for i in "${!ids[@]}"; do
                [[ "${kinds[$i]}" != "workspace" ]] && { power_apply_entry "start" "${kinds[$i]}" "${ids[$i]}" || return 1; }
            done
            for i in "${!ids[@]}"; do
                [[ "${kinds[$i]}" == "workspace" ]] && { power_apply_entry "start" "${kinds[$i]}" "${ids[$i]}" || return 1; }
            done
        else
            for i in "${!ids[@]}"; do
                [[ "${kinds[$i]}" == "workspace" ]] && { power_apply_entry "stop" "${kinds[$i]}" "${ids[$i]}" || return 1; }
            done
            for i in "${!ids[@]}"; do
                [[ "${kinds[$i]}" != "workspace" ]] && { power_apply_entry "stop" "${kinds[$i]}" "${ids[$i]}" || return 1; }
            done
        fi
        return 0
    fi

    for i in "${!ids[@]}"; do
        if [[ "${ids[$i]}" == "$target" ]]; then
            matched_idx+=("$i")
            continue
        fi
        if [[ "${kinds[$i]}" == "workspace" ]] && read -r ws_prefix _ _ < <(parse_workspace_metadata "${ids[$i]}" 2>/dev/null); then
            if [[ "$ws_prefix" == "${target}"* ]]; then
                matched_idx+=("$i")
            fi
        fi
    done

    if (( ${#matched_idx[@]} == 0 )); then
        log_warn "No installed lab or service matches '${target}'."
        return 1
    fi

    for i in "${matched_idx[@]}"; do
        power_apply_entry "$action" "${kinds[$i]}" "${ids[$i]}" || return 1
    done
}

power_management_menu() {
    local -a kinds=() ids=() labels=() states=() matched_idx=()
    local i=0 has_ws=0 choice="" prefix="" ws_prefix="" POWER_ACTION=""

    while true; do
        power_collect_environments kinds ids labels states
        if (( ${#ids[@]} == 0 )); then
            echo -e "${YELLOW}No installed lab environments or services found.${NC}"
            return 0
        fi

        has_ws=0
        local has_svc=0
        for i in "${!kinds[@]}"; do
            if [[ "${kinds[$i]}" == "workspace" ]]; then
                has_ws=1
            else
                has_svc=1
            fi
        done

        print_section "Start / Stop Environments"
        ui_card_open "Manageable Environments" "${#ids[@]} installed"
        if (( has_ws == 1 )); then
            ui_card_sub "Participant & Demo Labs"
            for i in "${!ids[@]}"; do
                [[ "${kinds[$i]}" == "workspace" ]] || continue
                if ui_tty; then
                    printf '  %b│%b    %2d) %-42s ' "$CYAN" "$NC" "$((i + 1))" "${labels[$i]}"
                    ui_format_state "${states[$i]}" 0
                    printf '\n'
                else
                    printf '  │    %2d) %-42s %s\n' "$((i + 1))" "${labels[$i]}" "${states[$i]}"
                fi
            done
        fi
        if (( has_svc == 1 )); then
            (( has_ws == 1 )) && ui_card_blank
            ui_card_sub "Shared & Demo Services"
            for i in "${!ids[@]}"; do
                [[ "${kinds[$i]}" != "workspace" ]] || continue
                if ui_tty; then
                    printf '  %b│%b    %2d) %-42s ' "$CYAN" "$NC" "$((i + 1))" "${labels[$i]}"
                    ui_format_state "${states[$i]}" 0
                    printf '\n'
                else
                    printf '  │    %2d) %-42s %s\n' "$((i + 1))" "${labels[$i]}" "${states[$i]}"
                fi
            done
        fi
        ui_card_close
        echo ""
        if (( has_ws == 1 )); then
            echo "   p) Start or stop labs matching a prefix (e.g., student)"
        fi
        echo "   a) Start or stop ALL environments"
        echo "   0) Back to the main menu"
        echo ""
        read -r -p "Select environment: " choice || { echo ""; return 0; }
        choice="${choice//[[:space:]]/}"

        if [[ "$choice" == "0" || -z "$choice" ]]; then
            echo "Cancelled."
            return 0
        fi

        if [[ "${choice,,}" == "p" || "${choice,,}" == "prefix" ]] && (( has_ws == 1 )); then
            read -r -p "Enter lab prefix to match (e.g., student, or Enter to cancel): " prefix || prefix=""
            prefix="${prefix//[[:space:]]/}"
            if [[ -z "$prefix" ]]; then
                echo "Cancelled."
                continue
            fi
            matched_idx=()
            for i in "${!ids[@]}"; do
                [[ "${kinds[$i]}" == "workspace" ]] || continue
                if read -r ws_prefix _ _ < <(parse_workspace_metadata "${ids[$i]}" 2>/dev/null); then
                    [[ "$ws_prefix" == "${prefix}"* ]] && matched_idx+=("$i")
                fi
            done
            if (( ${#matched_idx[@]} == 0 )); then
                log_warn "No installed lab environments match prefix '${prefix}'."
                continue
            fi
            log_info "Matched ${#matched_idx[@]} lab(s) for prefix '${prefix}':"
            for i in "${matched_idx[@]}"; do
                printf '  - %-40s %s\n' "${labels[$i]}" "${states[$i]}"
            done
            power_prompt_action "${#matched_idx[@]} '${prefix}*' lab(s)" || continue
            for i in "${matched_idx[@]}"; do
                power_apply_entry "$POWER_ACTION" "${kinds[$i]}" "${ids[$i]}" || return 1
            done
            continue
        fi

        if [[ "${choice,,}" == "a" || "${choice,,}" == "all" ]]; then
            power_prompt_action "ALL ${#ids[@]} environment(s)" || continue
            power_cli_control "$POWER_ACTION" "all" || return 1
            continue
        fi

        if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( 10#$choice < 1 || 10#$choice > ${#ids[@]} )); then
            echo "Invalid selection."
            continue
        fi

        i=$(( 10#$choice - 1 ))
        power_prompt_action "${labels[$i]}" || continue
        power_apply_entry "$POWER_ACTION" "${kinds[$i]}" "${ids[$i]}" || return 1
    done
}
