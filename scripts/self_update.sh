#!/bin/bash
# Version reporting (`--version`) and safe in-place self-updater (`--update [ref]`).
# Copies install.sh to a temporary file before executing so updating orchestrate.sh/install.sh
# on disk never corrupts the currently running Bash script offset.

lab_automation_version_string() {
    local git_desc="" file_ver=""
    if [[ -r "${SCRIPT_DIR}/.lab-automation-version" ]]; then
        file_ver="$(tr -d '\r\n' < "${SCRIPT_DIR}/.lab-automation-version")"
        [[ -n "$file_ver" ]] && { printf '%s\n' "$file_ver"; return 0; }
    fi
    if [[ -d "${SCRIPT_DIR}/.git" ]] && command -v git >/dev/null 2>&1; then
        git_desc="$(git -C "$SCRIPT_DIR" describe --tags --always 2>/dev/null || true)"
        [[ -n "$git_desc" ]] && { printf '%s\n' "$git_desc"; return 0; }
    fi
    printf 'unknown\n'
}

print_lab_automation_version() {
    printf 'Canonical Lab Automation %s (%s)\n' "$(lab_automation_version_string)" "$SCRIPT_DIR"
}

run_self_update() {
    local -a update_args=(--dir "$SCRIPT_DIR")
    local saw_prep_flag=0 saw_ref_flag=0

    while (( $# > 0 )); do
        case "$1" in
            -h | --help)
                local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
                cat <<EOF
Usage:
  ${cmd} --update [REF] [--prep] [--force] [--source-dir DIR]

Updates Canonical Lab Automation in place without touching running VMs,
OpenTofu workspaces (terraform.tfstate.d/), inventories, or ./output/ files.
Automatically backs up OpenTofu state before updating.

Examples:
  ${cmd} --update                 Update current branch (or main) to latest
  ${cmd} --update v1.1.0          Switch to release tag v1.1.0
  ${cmd} --update staging         Switch to staging branch
EOF
                return 0
                ;;
            --prep | --no-prep)
                saw_prep_flag=1
                update_args+=("$1")
                shift
                ;;
            --ref | --branch)
                [[ -n "${2:-}" ]] || { log_warn "$1 requires a value."; return 1; }
                saw_ref_flag=1
                update_args+=("$1" "$2")
                shift 2
                ;;
            --source-dir | --bin-dir)
                [[ -n "${2:-}" ]] || { log_warn "$1 requires a value."; return 1; }
                update_args+=("$1" "$(lab_resolve_caller_path "$2")")
                shift 2
                ;;
            --force | --no-launcher | --user-bin)
                update_args+=("$1")
                shift
                ;;
            -*)
                log_warn "Unknown --update option: $1"
                return 1
                ;;
            *)
                if (( saw_ref_flag == 1 )); then
                    log_warn "Unexpected extra argument '$1' after target ref."
                    return 1
                fi
                saw_ref_flag=1
                update_args+=(--ref "$1")
                shift
                ;;
        esac
    done

    if (( saw_prep_flag == 0 )); then
        update_args+=(--no-prep)
    fi

    if [[ ! -r "${SCRIPT_DIR}/install.sh" ]]; then
        log_warn "Cannot find ${SCRIPT_DIR}/install.sh for self-update."
        return 1
    fi

    local tmp_updater="" rc=0
    tmp_updater="$(mktemp /tmp/lab-self-update.XXXXXX.sh)"
    cp -f "${SCRIPT_DIR}/install.sh" "$tmp_updater"
    chmod 0700 "$tmp_updater"
    bash "$tmp_updater" "${update_args[@]}" || rc=$?
    rm -f -- "$tmp_updater"
    return "$rc"
}

run_self_uninstall() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
        cat <<EOF
Usage:
  ${cmd} --uninstall [--bin-dir DIR]

Removes the global 'lab-automation' CLI launcher while preserving your
installation directory, running VMs, OpenTofu state, and ./output/ files.
EOF
        return 0
    fi
    if [[ ! -r "${SCRIPT_DIR}/install.sh" ]]; then
        log_warn "Cannot find ${SCRIPT_DIR}/install.sh for --uninstall."
        return 1
    fi
    bash "${SCRIPT_DIR}/install.sh" --uninstall --dir "$SCRIPT_DIR" "$@"
}
