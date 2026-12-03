#!/bin/bash
# SSH Push & Remote Agent execution mode (`./orchestrate.sh --remote [user@]host[:port] ...`).
# Syncs the orchestrator bundle to a remote Ubuntu Server over SSH, auto-runs prep_host.sh
# when prerequisites are missing, runs orchestrate.sh on the remote host (inside a disconnect-safe
# tmux session for interactive menus), and pulls ./output/ deliverables back to the local laptop.
# shellcheck disable=SC2029

REMOTE_DEFAULT_DIR="lab-automation"
REMOTE_TMUX_SESSION="lab-automation"

# Parses "[user@]host[:port]" (including "[ipv6]:port") into REMOTE_USER, REMOTE_HOST, REMOTE_PORT.
remote_parse_target() {
    local spec="${1:-}" rest=""
    REMOTE_USER=""
    REMOTE_HOST=""
    REMOTE_PORT=""

    [[ -n "$spec" ]] || return 1
    if [[ "$spec" == *"@"* ]]; then
        REMOTE_USER="${spec%%@*}"
        rest="${spec#*@}"
        [[ "$REMOTE_USER" =~ ^[a-zA-Z_][a-zA-Z0-9._-]{0,63}$ ]] || {
            log_warn "Invalid SSH username '${REMOTE_USER}' in remote target '${spec}'."
            return 1
        }
    else
        rest="$spec"
    fi

    if [[ "$rest" =~ ^\[([0-9a-fA-F:]+)\](:([0-9]+))?$ ]]; then
        REMOTE_HOST="${BASH_REMATCH[1]}"
        REMOTE_PORT="${BASH_REMATCH[3]:-}"
    elif [[ "$rest" =~ ^([A-Za-z0-9._-]+)(:([0-9]+))?$ ]]; then
        REMOTE_HOST="${BASH_REMATCH[1]}"
        REMOTE_PORT="${BASH_REMATCH[3]:-}"
    else
        log_warn "Invalid remote target '${spec}'. Expected [user@]host[:port]."
        return 1
    fi

    if [[ -n "$REMOTE_PORT" ]]; then
        if (( 10#$REMOTE_PORT < 1 || 10#$REMOTE_PORT > 65535 )); then
            log_warn "Invalid SSH port '${REMOTE_PORT}' (expected 1-65535)."
            return 1
        fi
    fi
    return 0
}

remote_sanitize_host_slug() {
    local raw="$1" slug=""
    slug="${raw//[^A-Za-z0-9._-]/_}"
    [[ -n "$slug" ]] || slug="remote-host"
    printf '%s\n' "$slug"
}

remote_validate_dir_path() {
    local dir="$1"
    if [[ -z "$dir" || "$dir" == *".."* || ! "$dir" =~ ^[~A-Za-z0-9._/-]+$ ]]; then
        log_warn "Unsafe remote directory path '${dir}'. Use letters, digits, '.', '_', '-', or '/'."
        return 1
    fi
    return 0
}

# Streams the clean code bundle (never local .git, .terraform, tfstate, inventories, or outputs) as tar.gz.
remote_pack_code_bundle() {
    local -a items=(
        orchestrate.sh
        prep_host.sh
        versions.env
        main.tf
        .terraform.lock.hcl
        playbooks
        scripts
    )
    [[ -f "${SCRIPT_DIR}/install.sh" ]] && items+=(install.sh)
    COPYFILE_DISABLE=1 tar -czf - -C "$SCRIPT_DIR" "${items[@]}"
}

remote_print_usage() {
    local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
    cat <<EOF
Usage:
  ${cmd} --remote [user@]host[:port] [remote-options] [--] [args...]

Remote options:
  -i, --ssh-key FILE        Local SSH private key used to connect to the remote Ubuntu server
  -p, --port PORT           Remote SSH port (can also be given as user@host:PORT)
  -J, --jump HOST           SSH ProxyJump bastion (e.g. jumpuser@bastion.example.com)
  --remote-dir DIR          Target directory on the remote server (default: ~/lab-automation)
  --local-output DIR        Local folder for pulled deliverables (default: ./remote-outputs/<host>)
  --prep                    Force host preparation on the remote server before execution
  --prep-only               Prepare the remote host and exit
  --pull-only               Pull existing ./output/ from the remote server without running actions
  --no-pull                 Skip pulling ./output/ back to this machine after execution
  --tmux                    Run interactive menu inside a disconnect-safe remote tmux session
                            (with 50,000-line history & mouse wheel scroll enabled)
  -h, --help                Show this help message

Examples:
  ${cmd} --remote ubuntu@203.0.113.50
  ${cmd} --remote ubuntu@203.0.113.50 -i ~/.ssh/partner_ed25519
  ${cmd} --remote ubuntu@203.0.113.50 --preflight
  ${cmd} --remote ubuntu@203.0.113.50 --progress
  ${cmd} --remote ubuntu@203.0.113.50 --cards --pro-tokens ~/pro-tokens.txt
  ${cmd} --remote ubuntu@203.0.113.50 --pull-only
EOF
}

# Probes the remote host in one SSH call; prints key=value lines:
#   EUID=1000
#   USER=ubuntu
#   OS_ID=ubuntu
#   OS_VER=24.04
#   HAS_TMUX=1
#   NEEDS_PREP=0
#   ABS_REMOTE_DIR=/home/ubuntu/lab-automation
remote_probe_host() {
    local target_dest="$1" req_dir="$2"
    shift 2
    local -a ssh_opts=("$@")
    ssh "${ssh_opts[@]}" "$target_dest" bash -s -- "$req_dir" <<'PROBE_EOF'
set -euo pipefail
req_dir="$1"
export PATH="/snap/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
euid="$(id -u)"
ruser="$(id -un)"
os_id="unknown"
os_ver="unknown"
if [[ -r /etc/os-release ]]; then
    # shellcheck source=/dev/null
    source /etc/os-release
    os_id="${ID:-unknown}"
    os_ver="${VERSION_ID:-unknown}"
fi
has_tmux=0
command -v tmux >/dev/null 2>&1 && has_tmux=1

needs_prep=0
for tool in lxc tofu ansible-playbook python3 curl jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        needs_prep=1
        break
    fi
done
if [[ ! -s "${HOME}/.ssh/id_rsa_lab" || ! -s "${HOME}/.ssh/id_rsa_lab.pub" ]]; then
    needs_prep=1
fi
if (( needs_prep == 0 )); then
    # Check LXD reachability either directly or via sg lxd.
    if lxc storage list --format csv >/dev/null 2>&1; then
        :
    elif getent group lxd 2>/dev/null | grep -Eq "(^|:|,)${ruser}(,|$)" && sg lxd -c "lxc storage list --format csv" >/dev/null 2>&1; then
        :
    else
        needs_prep=1
    fi
fi

if [[ "$req_dir" == /* ]]; then
    abs_dir="$req_dir"
elif [[ "$req_dir" == "~/"* ]]; then
    abs_dir="${HOME}/${req_dir#\~/}"
else
    abs_dir="${HOME}/${req_dir}"
fi

printf 'EUID=%s\nUSER=%s\nOS_ID=%s\nOS_VER=%s\nHAS_TMUX=%s\nNEEDS_PREP=%s\nABS_REMOTE_DIR=%s\n' \
    "$euid" "$ruser" "$os_id" "$os_ver" "$has_tmux" "$needs_prep" "$abs_dir"
PROBE_EOF
}

# Pulls <abs_remote_dir>/output into <local_output_dir> atomically with 0700/0600 permissions.
remote_pull_outputs() {
    local target_dest="$1" abs_remote_dir="$2" local_output_dir="$3"
    shift 3
    local -a ssh_opts=("$@")
    local has_output="" stage_dir=""

    has_output="$(ssh "${ssh_opts[@]}" "$target_dest" bash -s -- "$abs_remote_dir" <<'CHECK_OUT_EOF'
set -euo pipefail
out_dir="$1/output"
if [[ -d "$out_dir" ]] && [[ -n "$(ls -A "$out_dir" 2>/dev/null || true)" ]]; then
    echo "present"
elif [[ -d "$out_dir" ]]; then
    echo "empty"
else
    echo "missing"
fi
CHECK_OUT_EOF
)" || {
        log_warn "Could not inspect remote output directory ${abs_remote_dir}/output."
        return 1
    }

    case "$has_output" in
        present)
            umask 077
            stage_dir="$(mktemp -d)"
            if ! ssh "${ssh_opts[@]}" "$target_dest" \
                "tar -czf - -C $(printf '%q' "${abs_remote_dir}/output") ." </dev/null \
                | tar -xzf - -C "$stage_dir"; then
                rm -rf -- "$stage_dir"
                log_warn "Failed to download deliverables from ${target_dest}:${abs_remote_dir}/output."
                return 1
            fi
            mkdir -p "$(dirname "$local_output_dir")"
            rm -rf -- "$local_output_dir"
            mv "$stage_dir" "$local_output_dir"
            chmod 700 "$local_output_dir"

            print_section "Remote Deliverables Synced to Local Machine"
            ui_card_open "Downloaded Lab Output" "${target_dest}"
            ui_card_kv "Local folder" "$(lab_display_path "$local_output_dir")/"
            if [[ -d "${local_output_dir}/student-kits" ]]; then
                local kit_n=0
                kit_n="$(find "${local_output_dir}/student-kits" -maxdepth 1 -name '*-kit.zip' 2>/dev/null | wc -l | tr -d ' ')"
                ui_card_kv "Student kits" "$(lab_display_path "${local_output_dir}/student-kits")/ (${kit_n} zip)"
            fi
            [[ -d "${local_output_dir}/student-cards" ]] && \
                ui_card_kv "Student cards" "$(lab_display_path "${local_output_dir}/student-cards")/"
            if [[ -d "${local_output_dir}/instructor" ]]; then
                local inst_files=""
                inst_files="$(cd "${local_output_dir}/instructor" && find . -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort | paste -sd ', ' - || true)"
                ui_card_kv "Instructor files" "$(lab_display_path "${local_output_dir}/instructor")/${inst_files:+ (${inst_files})}"
            fi
            [[ -d "${local_output_dir}/shared-services" ]] && \
                ui_card_kv "Shared services" "$(lab_display_path "${local_output_dir}/shared-services")/"
            ui_card_close
            ;;
        missing | empty)
            if [[ -d "$local_output_dir" ]]; then
                rm -rf -- "$local_output_dir"
                log_info "Removed local $(lab_display_path "$local_output_dir") (remote output directory was cleared)."
            fi
            ;;
    esac
    return 0
}

run_remote_orchestrate() {
    local target_spec="${1:-}"
    if [[ -z "$target_spec" || "$target_spec" == "-h" || "$target_spec" == "--help" ]]; then
        remote_print_usage
        [[ "$target_spec" == "-h" || "$target_spec" == "--help" ]] && return 0
        return 1
    fi
    shift

    local ssh_key="" ssh_port="" jump_host="" remote_dir="$REMOTE_DEFAULT_DIR" local_output_dir=""
    local force_prep=0 prep_only=0 pull_only=0 no_pull=0 use_tmux=0
    local explicit_host_addr=0 local_pro_tokens="" remote_pro_tokens=""
    local -a fwd_args=() ssh_opts=() env_pairs=()

    REMOTE_USER=""
    REMOTE_HOST=""
    REMOTE_PORT=""
    remote_parse_target "$target_spec" || return 1
    ssh_port="$REMOTE_PORT"

    while (( $# > 0 )); do
        case "$1" in
            -i | --ssh-key)
                [[ -n "${2:-}" ]] || { log_warn "$1 requires a key file path."; return 1; }
                ssh_key="$(lab_resolve_caller_path "$2")"
                shift 2
                ;;
            -p | --port)
                [[ -n "${2:-}" ]] || { log_warn "$1 requires a port number."; return 1; }
                if ! [[ "$2" =~ ^[0-9]+$ ]] || (( 10#$2 < 1 || 10#$2 > 65535 )); then
                    log_warn "Invalid SSH port '$2' (expected 1-65535)."
                    return 1
                fi
                ssh_port="$2"
                shift 2
                ;;
            -J | --jump)
                [[ -n "${2:-}" ]] || { log_warn "$1 requires a ProxyJump destination."; return 1; }
                jump_host="$2"
                shift 2
                ;;
            --remote-dir)
                [[ -n "${2:-}" ]] || { log_warn "--remote-dir requires a path."; return 1; }
                remote_dir="$2"
                shift 2
                ;;
            --local-output)
                [[ -n "${2:-}" ]] || { log_warn "--local-output requires a local directory path."; return 1; }
                local_output_dir="$(lab_resolve_caller_path "$2")"
                shift 2
                ;;
            --prep)
                force_prep=1
                shift
                ;;
            --prep-only)
                force_prep=1
                prep_only=1
                shift
                ;;
            --pull-only | --sync-output)
                pull_only=1
                shift
                ;;
            --no-pull)
                no_pull=1
                shift
                ;;
            --tmux)
                use_tmux=1
                shift
                ;;
            --no-tmux)
                use_tmux=0
                shift
                ;;
            -h | --help)
                remote_print_usage
                return 0
                ;;
            --)
                shift
                while (( $# > 0 )); do
                    [[ "$1" == "--host-address" ]] && explicit_host_addr=1
                    if [[ "$1" == "--pro-tokens" && -n "${2:-}" ]]; then
                        local_pro_tokens="$(lab_resolve_caller_path "$2")"
                        fwd_args+=("--pro-tokens" "__REMOTE_PRO_TOKENS__")
                        shift 2
                        continue
                    fi
                    fwd_args+=("$1")
                    shift
                done
                break
                ;;
            *)
                [[ "$1" == "--host-address" ]] && explicit_host_addr=1
                if [[ "$1" == "--pro-tokens" && -n "${2:-}" ]]; then
                    local_pro_tokens="$(lab_resolve_caller_path "$2")"
                    fwd_args+=("--pro-tokens" "__REMOTE_PRO_TOKENS__")
                    shift 2
                    continue
                fi
                fwd_args+=("$1")
                shift
                ;;
        esac
    done

    remote_validate_dir_path "$remote_dir" || return 1

    if ! command -v ssh >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
        log_warn "Local 'ssh' and 'tar' CLI tools are required for --remote mode."
        return 1
    fi
    if [[ -n "$ssh_key" && ! -r "$ssh_key" ]]; then
        log_warn "Cannot read SSH private key: ${ssh_key}"
        return 1
    fi
    if [[ -n "$local_pro_tokens" && ! -r "$local_pro_tokens" ]]; then
        log_warn "Cannot read local Ubuntu Pro tokens file: ${local_pro_tokens}"
        return 1
    fi

    local host_slug=""
    host_slug="$(remote_sanitize_host_slug "$REMOTE_HOST")"
    [[ -n "$local_output_dir" ]] || local_output_dir="${SCRIPT_DIR}/remote-outputs/${host_slug}"

    local target_dest="$REMOTE_HOST"
    [[ -n "$REMOTE_USER" ]] && target_dest="${REMOTE_USER}@${REMOTE_HOST}"

    local sock_dir=""
    sock_dir="$(mktemp -d /tmp/lab-ssh.XXXXXX)"
    chmod 700 "$sock_dir"
    ssh_opts=(
        -o "ControlMaster=auto"
        -o "ControlPersist=10m"
        -o "ControlPath=${sock_dir}/s"
        -o "ServerAliveInterval=30"
        -o "ServerAliveCountMax=3"
    )
    [[ -n "$ssh_port" ]] && ssh_opts+=(-p "$ssh_port")
    [[ -n "$ssh_key" ]] && ssh_opts+=(-i "$ssh_key" -o "IdentitiesOnly=yes")
    [[ -n "$jump_host" ]] && ssh_opts+=(-J "$jump_host")

    cleanup_remote_mux() {
        ssh "${ssh_opts[@]}" -O exit "$target_dest" >/dev/null 2>&1 || true
        rm -rf -- "$sock_dir"
    }

    print_section "Remote Host Connection (${target_dest})"
    log_info "Probing remote host ${target_dest}..."
    local probe_out="" r_euid="" r_user="" r_os_id="" r_os_ver="" r_has_tmux=0 r_needs_prep=0 abs_remote_dir=""
    if ! probe_out="$(remote_probe_host "$target_dest" "$remote_dir" "${ssh_opts[@]}")"; then
        cleanup_remote_mux
        log_warn "Could not connect to ${target_dest} over SSH."
        return 1
    fi

    local k="" v=""
    while IFS='=' read -r k v; do
        case "$k" in
            EUID)           r_euid="$v" ;;
            USER)           r_user="$v" ;;
            OS_ID)          r_os_id="$v" ;;
            OS_VER)         r_os_ver="$v" ;;
            HAS_TMUX)       r_has_tmux="$v" ;;
            NEEDS_PREP)     r_needs_prep="$v" ;;
            ABS_REMOTE_DIR) abs_remote_dir="$v" ;;
        esac
    done <<< "$probe_out"

    if [[ "$r_euid" == "0" ]]; then
        cleanup_remote_mux
        log_warn "Remote SSH target ${target_dest} logged in as root."
        log_warn "Connect as a non-root sudo user instead (for example: ${LAB_CLI_NAME:-./orchestrate.sh} --remote ubuntu@${REMOTE_HOST})."
        return 1
    fi

    if [[ "$r_os_id" != "ubuntu" ]]; then
        log_warn "Remote OS reported ID='${r_os_id}' (${r_os_ver}); Ubuntu Server 22.04/24.04 LTS is recommended."
    else
        log_info "Connected to Ubuntu ${r_os_ver} as '${r_user}' (remote workspace: ${abs_remote_dir})."
    fi

    if (( pull_only == 1 )); then
        local pull_rc=0
        remote_pull_outputs "$target_dest" "$abs_remote_dir" "$local_output_dir" "${ssh_opts[@]}" || pull_rc=$?
        cleanup_remote_mux
        return "$pull_rc"
    fi

    log_info "Syncing lab-automation bundle to ${target_dest}:${abs_remote_dir}..."
    if ! remote_pack_code_bundle | ssh "${ssh_opts[@]}" "$target_dest" \
        "umask 077 && mkdir -p $(printf '%q' "$abs_remote_dir") && tar -xzf - -C $(printf '%q' "$abs_remote_dir")"; then
        cleanup_remote_mux
        log_warn "Failed to sync lab-automation files to ${target_dest}:${abs_remote_dir}."
        return 1
    fi

    if (( force_prep == 1 || r_needs_prep == 1 )); then
        if (( force_prep == 1 )); then
            log_info "Preparing remote host ${target_dest} (--prep requested)..."
        else
            log_info "Remote host is missing LXD/OpenTofu/Ansible prerequisites; preparing ${target_dest}..."
        fi
        local -a prep_tty=()
        [[ -t 0 && -t 1 ]] && prep_tty=(-t)
        if ! ssh "${prep_tty[@]}" "${ssh_opts[@]}" "$target_dest" \
            "cd $(printf '%q' "$abs_remote_dir") && ./prep_host.sh"; then
            cleanup_remote_mux
            log_warn "Remote host preparation failed on ${target_dest}."
            return 1
        fi
        # Reset ControlMaster so subsequent SSH sessions pick up newly added 'lxd' group membership!
        ssh "${ssh_opts[@]}" -O exit "$target_dest" >/dev/null 2>&1 || true
        if (( prep_only == 1 )); then
            cleanup_remote_mux
            log_success "Remote host preparation complete on ${target_dest}."
            return 0
        fi
    fi

    if [[ -n "$local_pro_tokens" ]]; then
        remote_pro_tokens="${abs_remote_dir}/.tmp-pro-tokens.$$"
        if ! ssh "${ssh_opts[@]}" "$target_dest" \
            "umask 077 && cat > $(printf '%q' "$remote_pro_tokens") && chmod 600 $(printf '%q' "$remote_pro_tokens")" \
            < "$local_pro_tokens"; then
            cleanup_remote_mux
            log_warn "Failed to stage Ubuntu Pro tokens file to ${target_dest}."
            return 1
        fi
        local idx=0
        for idx in "${!fwd_args[@]}"; do
            [[ "${fwd_args[$idx]}" == "__REMOTE_PRO_TOKENS__" ]] && fwd_args[idx]="$remote_pro_tokens"
        done
    fi

    if (( explicit_host_addr == 0 )); then
        env_pairs+=("TB_HOST_ADDRESS=${TB_HOST_ADDRESS:-$REMOTE_HOST}")
    fi
    env_pairs+=("TB_HOST_USER=${TB_HOST_USER:-$r_user}")

    # Forward any valid version overrides exported in the caller's environment.
    local vkey="" vval=""
    for vkey in "${VERSION_KEYS[@]}"; do
        vval="$(printenv "$vkey" || true)"
        [[ -n "$vval" ]] && env_pairs+=("${vkey}=${vval}")
    done

    local quoted_env="" pair="" quoted_fwd="" arg=""
    for pair in "${env_pairs[@]}"; do
        quoted_env+="$(printf '%q ' "$pair")"
    done
    for arg in "${fwd_args[@]}"; do
        quoted_fwd+="$(printf '%q ' "$arg")"
    done

    local inner_cmd=""
    inner_cmd="cd $(printf '%q' "$abs_remote_dir") && export PATH=\"/snap/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:\$PATH\" && env ${quoted_env}./orchestrate.sh ${quoted_fwd}"
    local remote_runner=""
    local is_interactive_menu=0
    if (( ${#fwd_args[@]} == 0 )) && [[ -t 0 && -t 1 ]]; then
        is_interactive_menu=1
    fi

    if (( is_interactive_menu == 1 && use_tmux == 1 && r_has_tmux == 1 )); then
        local q_inner="" q_tmux=""
        printf -v q_inner '%q' "$inner_cmd"
        printf -v q_tmux 'tmux -L lab-automation new-session -A -s %q %q \; set-option -g history-limit 50000 \; set-option -g mouse on' \
            "$REMOTE_TMUX_SESSION" "bash -c ${q_inner}"
        log_info "Opening disconnect-safe remote tmux session '${REMOTE_TMUX_SESSION}' on ${target_dest}..."
        log_info "Tip: mouse wheel scrolls; hold Shift while dragging to copy text, or detach with Ctrl-B D."
        remote_runner="if [[ \" \$(id -nG) \" != *\" lxd \"* ]] && getent group lxd 2>/dev/null | grep -Eq \"(^|:|,)\$(id -un)(,|\$)\"; then exec sg lxd -c $(printf '%q' "$q_tmux"); else exec ${q_tmux}; fi"
    else
        remote_runner="if [[ \" \$(id -nG) \" != *\" lxd \"* ]] && getent group lxd 2>/dev/null | grep -Eq \"(^|:|,)\$(id -un)(,|\$)\"; then exec sg lxd -c $(printf '%q' "$inner_cmd"); else eval $(printf '%q' "$inner_cmd"); fi"
    fi

    local -a run_tty=()
    [[ -t 0 && -t 1 ]] && run_tty=(-t)

    local run_rc=0
    ssh "${run_tty[@]}" "${ssh_opts[@]}" "$target_dest" "$remote_runner" || run_rc=$?

    if [[ -n "$remote_pro_tokens" ]]; then
        ssh "${ssh_opts[@]}" "$target_dest" "rm -f -- $(printf '%q' "$remote_pro_tokens")" </dev/null >/dev/null 2>&1 || true
    fi

    if (( no_pull == 0 )); then
        case "${fwd_args[0]:-}" in
            --prepare | --prep | --prepare-host | --preflight | --check | --version | -v | -h | --help) ;;
            *)
                remote_pull_outputs "$target_dest" "$abs_remote_dir" "$local_output_dir" "${ssh_opts[@]}" || true
                ;;
        esac
    fi

    cleanup_remote_mux
    return "$run_rc"
}
