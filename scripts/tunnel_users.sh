#!/bin/bash
# Unprivileged per-participant OS SSH tunnel account manager.
# Creates strictly isolated host accounts (no sudo, never in 'lxd'/'adm'/'docker',
# locked password, SSH key auth via id_rsa_lab.pub) so participants can run
# sshuttle, SOCKS5 (-D 1080), and ProxyJump (-J) without sharing the instructor's
# administrative OS account.
# shellcheck disable=SC2034

TUNNEL_USERS_STATE_DIR="${TUNNEL_USERS_STATE_DIR:-${HOME}/.local/state/lab-automation/tunnel-users}"
TUNNEL_USERS_REGISTRY="${TUNNEL_USERS_STATE_DIR}/managed-users.txt"
TUNNEL_USERS_COMMENT_TAG="lab-automation-student-tunnel"

FORBIDDEN_TUNNEL_GROUPS=(sudo admin wheel lxd docker libvirt adm root shadow disk)

tunnel_users_print_usage() {
    local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
    cat <<EOF
Usage:
  ${cmd} --tunnel-users [status|sync|create|remove] [options]

Manages unprivileged OS SSH tunnel accounts on the lab host (zero sudo, never in
the 'lxd' group, locked password, authorized with id_rsa_lab.pub) and automatically
updates participant access cards and <lab>-kit.zip helpers (connect.sh / connect.ps1)
to use each student's own tunnel username.

Subcommands:
  status                List managed participant tunnel accounts on this host (default)
  sync                  Create/verify tunnel accounts for all active training labs
                        and refresh participant cards & kits
  create <prefix> <N>   Create/verify <prefix>01..<prefix>NN tunnel accounts (N: 1-50)
  remove [all|<user>]   Remove managed tunnel accounts (default: all managed accounts)

Options:
  --host-address HOST   Lab host IP/FQDN to embed when refreshing cards & kits
  -h, --help            Show this help message
EOF
}

tunnel_users_validate_username() {
    local user="${1:-}"
    [[ "$user" =~ ^[a-z][a-z0-9_-]{1,30}$ ]] || return 1
    case "$user" in
        root | ubuntu | admin | administrator | daemon | nobody | sshd | lxd | maas | landscape | postgres | juju)
            return 1
            ;;
    esac
    return 0
}

tunnel_users_passwd_entry() {
    local user="$1"
    getent passwd "$user" 2>/dev/null || true
}

tunnel_users_user_groups() {
    local user="$1"
    id -Gn "$user" 2>/dev/null || true
}

# Returns 0 only if <user> exists AND carries our GECOS ownership tag (or is listed in
# managed-users.txt) AND is not the current operator or a member of any privileged group.
tunnel_users_is_managed() {
    local user="$1" pw_line="" gecos="" grp="" groups_str="" current_user=""
    tunnel_users_validate_username "$user" || return 1
    current_user="${USER:-$(id -un 2>/dev/null || true)}"
    [[ "$user" != "$current_user" ]] || return 1

    pw_line="$(tunnel_users_passwd_entry "$user")"
    [[ -n "$pw_line" ]] || return 1
    IFS=':' read -r _ _ uid _ gecos _ _ <<< "$pw_line"
    [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 )) || return 1

    groups_str=" $(tunnel_users_user_groups "$user") "
    for grp in "${FORBIDDEN_TUNNEL_GROUPS[@]}"; do
        if [[ "$groups_str" == *" ${grp} "* ]]; then
            return 1
        fi
    done

    if [[ "$gecos" == *"${TUNNEL_USERS_COMMENT_TAG}"* ]]; then
        return 0
    fi
    if [[ -f "$TUNNEL_USERS_REGISTRY" ]] && grep -Fxq "$user" "$TUNNEL_USERS_REGISTRY" 2>/dev/null; then
        return 0
    fi
    return 1
}

tunnel_users_record_user() {
    local user="$1"
    umask 077
    mkdir -p "$TUNNEL_USERS_STATE_DIR" || return 1
    chmod 700 "$TUNNEL_USERS_STATE_DIR" || return 1
    touch "$TUNNEL_USERS_REGISTRY" || return 1
    chmod 600 "$TUNNEL_USERS_REGISTRY" || return 1
    if ! grep -Fxq "$user" "$TUNNEL_USERS_REGISTRY" 2>/dev/null; then
        printf '%s\n' "$user" >> "$TUNNEL_USERS_REGISTRY"
    fi
}

tunnel_users_unrecord_user() {
    local user="$1" tmp_file=""
    [[ -f "$TUNNEL_USERS_REGISTRY" ]] || return 0
    tmp_file="${TUNNEL_USERS_REGISTRY}.tmp.$$"
    grep -Fxv "$user" "$TUNNEL_USERS_REGISTRY" > "$tmp_file" 2>/dev/null || true
    mv -f "$tmp_file" "$TUNNEL_USERS_REGISTRY"
    chmod 600 "$TUNNEL_USERS_REGISTRY" 2>/dev/null || true
    if [[ ! -s "$TUNNEL_USERS_REGISTRY" ]]; then
        rm -f -- "$TUNNEL_USERS_REGISTRY"
    fi
}

# Lists all currently existing OS accounts managed by tunnel_users.
tunnel_users_list() {
    local -a found=()
    local user="" line="" gecos=""
    declare -A seen=()

    if [[ -f "$TUNNEL_USERS_REGISTRY" ]]; then
        while IFS= read -r user || [[ -n "$user" ]]; do
            user="${user//[[:space:]]/}"
            [[ -n "$user" ]] || continue
            if [[ -z "${seen[$user]:-}" ]] && tunnel_users_is_managed "$user"; then
                seen["$user"]=1
                found+=("$user")
            fi
        done < "$TUNNEL_USERS_REGISTRY"
    fi

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        IFS=':' read -r user _ _ _ gecos _ _ <<< "$line"
        if [[ "$gecos" == *"${TUNNEL_USERS_COMMENT_TAG}"* && -z "${seen[$user]:-}" ]]; then
            if tunnel_users_is_managed "$user"; then
                seen["$user"]=1
                found+=("$user")
            fi
        fi
    done < <(getent passwd 2>/dev/null || true)

    if (( ${#found[@]} > 0 )); then
        printf '%s\n' "${found[@]}" | sort -u
    fi
}

tunnel_users_ensure_pubkey() {
    local key_path="${SSH_KEY_PATH:-$HOME/.ssh/id_rsa_lab}"
    local pub_path="${key_path}.pub"
    if [[ ! -s "$pub_path" ]]; then
        if [[ -f "$key_path" ]]; then
            ssh-keygen -y -f "$key_path" > "$pub_path"
            chmod 0644 "$pub_path"
        else
            log_warn "Lab SSH public key not found at ${pub_path}. Run '${LAB_CLI_NAME:-./orchestrate.sh} --prepare' first."
            return 1
        fi
    fi
    cat "$pub_path"
}

# Ensures a single unprivileged participant tunnel account exists with id_rsa_lab.pub.
# Refuses to touch pre-existing non-managed accounts so existing human/service users stay safe.
tunnel_users_ensure_one() {
    local user="$1" pubkey="$2"
    local pw_line="" home_dir="" current_user=""

    if ! tunnel_users_validate_username "$user"; then
        log_warn "Invalid or reserved tunnel username '${user}'."
        return 1
    fi
    current_user="${USER:-$(id -un 2>/dev/null || true)}"
    if [[ "$user" == "$current_user" ]]; then
        log_warn "Refusing to modify current operator account '${user}'."
        return 1
    fi

    pw_line="$(tunnel_users_passwd_entry "$user")"
    if [[ -n "$pw_line" ]]; then
        if ! tunnel_users_is_managed "$user"; then
            log_warn "OS user '${user}' already exists and was not created by lab-automation; refusing to modify it."
            return 1
        fi
    else
        sudo useradd -m -s /bin/bash -c "${TUNNEL_USERS_COMMENT_TAG}" "$user" || return 1
        sudo passwd -l "$user" >/dev/null 2>&1 || sudo usermod -L "$user" >/dev/null 2>&1 || true
    fi

    # Double-check group isolation: never allow a tunnel account in privileged groups.
    local grp="" groups_str=""
    groups_str=" $(tunnel_users_user_groups "$user") "
    for grp in "${FORBIDDEN_TUNNEL_GROUPS[@]}"; do
        if [[ "$groups_str" == *" ${grp} "* ]]; then
            log_warn "Security check failed: user '${user}' belongs to privileged group '${grp}'."
            return 1
        fi
    done

    pw_line="$(tunnel_users_passwd_entry "$user")"
    IFS=':' read -r _ _ _ _ _ home_dir _ <<< "$pw_line"
    [[ -n "$home_dir" && "$home_dir" == /home/* ]] || {
        log_warn "Unexpected home directory '${home_dir}' for tunnel user '${user}'."
        return 1
    }

    sudo install -d -m 0700 -o "$user" -g "$user" "${home_dir}/.ssh" || return 1
    printf '%s\n' "$pubkey" | sudo tee "${home_dir}/.ssh/authorized_keys" >/dev/null || return 1
    sudo chown "${user}:${user}" "${home_dir}/.ssh/authorized_keys" || return 1
    sudo chmod 0600 "${home_dir}/.ssh/authorized_keys" || return 1
    sudo chmod 0750 "$home_dir" || true

    tunnel_users_record_user "$user" || return 1
}

# Creates/updates tunnel accounts for an explicit list of usernames.
tunnel_users_ensure_list() {
    local -a users=("$@")
    local pubkey="" user="" count=0

    if (( ${#users[@]} == 0 )); then
        log_warn "No participant usernames specified for tunnel account setup."
        return 1
    fi
    pubkey="$(tunnel_users_ensure_pubkey)" || return 1

    for user in "${users[@]}"; do
        tunnel_users_ensure_one "$user" "$pubkey" || return 1
        count=$((count + 1))
    done
    log_success "Configured ${count} isolated SSH tunnel account(s): ${users[0]}..${users[$((count - 1))]} (no sudo, no lxd group)."
}

# Creates <prefix>01..<prefix>NN accounts.
tunnel_users_create_range() {
    local prefix="${1:-}" count="${2:-}" i=0
    local -a target_users=()

    prefix="${prefix,,}"
    if [[ ! "$prefix" =~ ^[a-z][a-z0-9]{0,20}$ ]]; then
        log_warn "Invalid prefix '${prefix}'. Start with a letter and use up to 21 lowercase letters/digits."
        return 1
    fi
    if [[ ! "$count" =~ ^[1-9][0-9]*$ ]] || (( count > ${BATCH_MAX_LABS:-50} )); then
        log_warn "Invalid count '${count}'. Expected a whole number from 1 to ${BATCH_MAX_LABS:-50}."
        return 1
    fi

    for (( i = 1; i <= count; i++ )); do
        target_users+=("$(printf '%s%02d' "$prefix" "$i")")
    done
    tunnel_users_ensure_list "${target_users[@]}"
}

# Discovers active training participant names (<lab> from *_training-* workspaces) and creates accounts.
tunnel_users_sync_from_labs() {
    local -a labs=() participants=()
    local entry="" lab="" _ws="" _sc="" mode=""
    declare -A seen=()

    mapfile -t labs < <(lab_overview_list_labs)
    for entry in "${labs[@]}"; do
        read -r lab _ws _sc mode <<< "$entry"
        [[ "$mode" == "training" ]] || continue
        if [[ -z "${seen[$lab]:-}" ]]; then
            seen["$lab"]=1
            participants+=("$lab")
        fi
    done

    if (( ${#participants[@]} == 0 )); then
        log_warn "No active training labs found on this host. Deploy training labs first or use '--tunnel-users create <prefix> <count>'."
        return 1
    fi

    tunnel_users_ensure_list "${participants[@]}" || return 1
    tb_write_access_cards || log_warn "Could not refresh participant access cards."
}

# Removes a single managed tunnel account (terminating any open SSH tunnel processes owned by that UID).
tunnel_users_remove_one() {
    local user="$1" pw_line="" uid="" pid=""

    if [[ -z "$(tunnel_users_passwd_entry "$user")" ]]; then
        tunnel_users_unrecord_user "$user"
        return 0
    fi
    if ! tunnel_users_is_managed "$user"; then
        log_warn "Skipping '${user}': account was not created by lab-automation (or has privileged group membership)."
        return 1
    fi

    pw_line="$(tunnel_users_passwd_entry "$user")"
    IFS=':' read -r _ _ uid _ _ _ _ <<< "$pw_line"
    if [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 )); then
        while IFS= read -r pid; do
            [[ "$pid" =~ ^[0-9]+$ ]] || continue
            sudo kill -TERM "$pid" 2>/dev/null || true
        done < <(ps -u "$uid" -o pid= 2>/dev/null | awk '{print $1}' || true)
    fi

    sudo userdel -r "$user" >/dev/null 2>&1 || sudo userdel "$user" >/dev/null 2>&1 || {
        log_warn "Could not remove OS user '${user}'."
        return 1
    }
    tunnel_users_unrecord_user "$user"
}

tunnel_users_remove_all() {
    local -a managed=()
    local user="" removed=0
    mapfile -t managed < <(tunnel_users_list)
    if (( ${#managed[@]} == 0 )); then
        [[ "${1:-}" == "quiet" ]] || log_info "No managed student tunnel accounts found on this host."
        return 0
    fi
    for user in "${managed[@]}"; do
        tunnel_users_remove_one "$user" || return 1
        removed=$((removed + 1))
    done
    log_success "Removed ${removed} managed student tunnel account(s)."
}

tunnel_users_status() {
    local -a managed=()
    local user="" grps=""
    mapfile -t managed < <(tunnel_users_list)

    print_section "Student SSH Tunnel Accounts"
    if (( ${#managed[@]} == 0 )); then
        echo "  No managed student tunnel accounts are currently configured on this host."
        echo "  Create them automatically for active training labs with:"
        echo "    ${LAB_CLI_NAME:-./orchestrate.sh} --tunnel-users sync"
        return 0
    fi

    ui_card_open "Managed Tunnel Accounts" "${#managed[@]} active (unprivileged)"
    printf '  │  %-18s %-22s %s\n' "USERNAME" "GROUPS" "AUTH & ISOLATION"
    printf '  │  %-18s %-22s %s\n' "------------------" "----------------------" "------------------------------------"
    for user in "${managed[@]}"; do
        grps="$(tunnel_users_user_groups "$user")"
        printf '  │  %-18s %-22s %s\n' "$user" "${grps:-$user}" "id_rsa_lab.pub · locked pw · no sudo/lxd"
    done
    ui_card_close
}

tunnel_users_menu() {
    local choice="" prefix="" count="" confirm=""
    local -a managed=()

    while true; do
        mapfile -t managed < <(tunnel_users_list)
        print_section "STUDENT SSH TUNNEL ACCOUNTS"
        echo "  Creates isolated OS accounts (no sudo, never in 'lxd' group) authorized"
        echo "  with id_rsa_lab.pub so each participant tunnels with their own username."
        echo ""
        echo "  Currently managed accounts: ${#managed[@]}$( (( ${#managed[@]} > 0 )) && printf ' (%s..%s)' "${managed[0]}" "${managed[$((${#managed[@]} - 1))]}" )"
        echo ""
        echo "    1) Sync accounts from active training labs & refresh student kits"
        echo "    2) Create accounts by prefix & count (e.g., student01..student12)"
        echo "    3) Show managed tunnel accounts"
        echo "    4) Remove all managed tunnel accounts"
        echo "    0) Back"
        echo ""
        read -r -p "Select tunnel account action: " choice || { echo ""; return 0; }
        choice="${choice//[[:space:]]/}"
        case "$choice" in
            1)
                tunnel_users_sync_from_labs || return $?
                ;;
            2)
                read -r -p "Participant username prefix [student]: " prefix || prefix=""
                prefix="${prefix:-student}"
                read -r -p "Number of accounts [6] (1-${BATCH_MAX_LABS:-50}): " count || count=""
                count="${count:-6}"
                tunnel_users_create_range "$prefix" "$count" || return $?
                if tofu workspace list 2>/dev/null | grep -q '_training-'; then
                    tb_write_access_cards || log_warn "Could not refresh participant access cards."
                fi
                ;;
            3)
                tunnel_users_status
                ;;
            4)
                if (( ${#managed[@]} == 0 )); then
                    log_info "No managed student tunnel accounts to remove."
                    continue
                fi
                log_warn "This removes ${#managed[@]} managed OS tunnel account(s): ${managed[*]}"
                read -r -p "Type 'yes' to remove these accounts: " confirm || confirm=""
                [[ "$confirm" == "yes" ]] || { echo "Cancelled."; continue; }
                tunnel_users_remove_all || return $?
                if tofu workspace list 2>/dev/null | grep -q '_training-'; then
                    tb_write_access_cards || log_warn "Could not refresh participant access cards."
                fi
                ;;
            0 | "")
                return 0
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid selection '${choice}'. Enter 0-4."
                    return 1
                fi
                echo "Invalid selection. Enter a number from 0 to 4."
                ;;
        esac
    done
}

tunnel_users_cli() {
    local sub="status" arg1="" arg2="" refresh_cards=0
    local -a positional=()

    while (( $# > 0 )); do
        case "$1" in
            --host-address)
                [[ -n "${2:-}" ]] || { log_warn "--host-address requires an IP or hostname."; return 1; }
                TB_HOST_ADDRESS="$2"
                refresh_cards=1
                shift 2
                ;;
            -h | --help | help)
                tunnel_users_print_usage
                return 0
                ;;
            -*)
                log_warn "Unknown option for --tunnel-users: $1"
                tunnel_users_print_usage
                return 1
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    if (( ${#positional[@]} > 0 )); then
        sub="${positional[0]}"
        arg1="${positional[1]:-}"
        arg2="${positional[2]:-}"
    fi

    case "$sub" in
        status | list)
            tunnel_users_status
            ;;
        sync)
            tunnel_users_sync_from_labs
            ;;
        create)
            if [[ -z "$arg1" || -z "$arg2" ]]; then
                log_warn "Usage: ${LAB_CLI_NAME:-./orchestrate.sh} --tunnel-users create <prefix> <count>"
                return 1
            fi
            tunnel_users_create_range "$arg1" "$arg2" || return 1
            if (( refresh_cards == 1 )) || tofu workspace list 2>/dev/null | grep -q '_training-'; then
                tb_write_access_cards || log_warn "Could not refresh participant access cards."
            fi
            ;;
        remove | delete)
            if [[ -z "$arg1" || "$arg1" == "all" ]]; then
                tunnel_users_remove_all || return 1
            else
                tunnel_users_remove_one "$arg1" || return 1
                log_success "Removed managed tunnel account '${arg1}'."
            fi
            if tofu workspace list 2>/dev/null | grep -q '_training-'; then
                tb_write_access_cards || log_warn "Could not refresh participant access cards."
            fi
            ;;
        *)
            log_warn "Unknown --tunnel-users action '${sub}'. Expected: status, sync, create, or remove."
            tunnel_users_print_usage
            return 1
            ;;
    esac
}
