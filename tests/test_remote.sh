#!/bin/bash
# Unit & integration tests for SSH Push & Remote Agent mode (--remote / scripts/remote.sh).
# shellcheck disable=SC2034
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
export LAB_OUTPUT_DIR="$TMP/local-out"

# shellcheck source=../orchestrate.sh
source "${REPO_ROOT}/orchestrate.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "Expected '$2' in: $1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "Did not expect '$2' in: $1"; }

# 1. Target parser: user@host, bare host, :port, bracketed IPv6, and invalid rejections.
(
    remote_parse_target "ubuntu@203.0.113.50"
    [[ "$REMOTE_USER|$REMOTE_HOST|$REMOTE_PORT" == "ubuntu|203.0.113.50|" ]] || fail "Parsed ubuntu@203.0.113.50 wrong"

    remote_parse_target "lab-host.internal:2222"
    [[ "$REMOTE_USER|$REMOTE_HOST|$REMOTE_PORT" == "|lab-host.internal|2222" ]] || fail "Parsed host:port wrong"

    remote_parse_target "admin@[2001:db8::42]:2200"
    [[ "$REMOTE_USER|$REMOTE_HOST|$REMOTE_PORT" == "admin|2001:db8::42|2200" ]] || fail "Parsed IPv6 target wrong"

    for bad in "" "ubuntu@bad host" "ubuntu@host:0" "ubuntu@host:70000" "bad;user@host" "user@host;id"; do
        if remote_parse_target "$bad" >/dev/null 2>&1; then
            fail "Expected invalid target '$bad' to be rejected"
        fi
    done

    for bad_dir in "" "../escape" "/tmp/bad space" "dir;rm"; do
        if remote_validate_dir_path "$bad_dir" >/dev/null 2>&1; then
            fail "Expected unsafe remote dir '$bad_dir' to be rejected"
        fi
    done
)

# 2. Code bundle allowlist: contains required scripts/playbooks and excludes .git / state / outputs.
(
    unpack="$TMP/unpacked-bundle"
    mkdir -p "$unpack"
    remote_pack_code_bundle | tar -xzf - -C "$unpack"
    for required in orchestrate.sh prep_host.sh versions.env main.tf .terraform.lock.hcl \
        playbooks/microcloud.yml scripts/remote.sh scripts/training_bundle.sh scripts/tunnel_users.sh; do
        [[ -e "$unpack/$required" ]] || fail "Missing $required in remote code bundle"
    done
    for forbidden in .git .terraform terraform.tfstate terraform.tfstate.d output remote-outputs; do
        [[ ! -e "$unpack/$forbidden" ]] || fail "Forbidden path $forbidden leaked into remote code bundle"
    done
)

# 3. Root login rejection before syncing files.
(
    ssh() {
        # Ignore ControlMaster exit calls
        [[ "$*" == *"-O exit"* ]] && return 0
        cat >/dev/null || true
        printf 'EUID=0\nUSER=root\nOS_ID=ubuntu\nOS_VER=24.04\nHAS_TMUX=1\nNEEDS_PREP=0\nABS_REMOTE_DIR=/root/lab-automation\n'
    }
    rc=0
    out="$(run_remote_orchestrate "root@203.0.113.99" 2>&1)" || rc=$?
    [[ "$rc" == "1" ]] || fail "Root remote login must fail with rc=1, got $rc"
    assert_contains "$out" "logged in as root"
    assert_contains "$out" "ubuntu@203.0.113.99"
)

# 4. Full simulated SSH workflow: auto-prep, ControlMaster reset, --pro-tokens staging & cleanup,
#    TB_HOST_ADDRESS/TB_HOST_USER injection, and pulling remote ./output/ to local ./remote-outputs/<host>/.
(
    FAKE_REMOTE="$TMP/fake-remote-home/lab-automation"
    LOCAL_PULL="$TMP/pulled/203.0.113.50"
    SSH_LOG="$TMP/ssh-calls.log"
    : > "$SSH_LOG"

    printf 'ProTok0001\nProTok0002\n' > "$TMP/my-tokens.txt"
    chmod 600 "$TMP/my-tokens.txt"
    printf 'DUMMY_KEY\n' > "$TMP/partner_key"
    chmod 600 "$TMP/partner_key"

    ssh() {
        local args=("$@")
        echo "SSH: $*" >> "$SSH_LOG"
        if [[ "$*" == *"-O exit"* ]]; then
            return 0
        fi
        local last="${args[${#args[@]}-1]}"
        local prev="${args[${#args[@]}-2]:-}"

        # Probe call: `ssh ... target bash -s -- lab-automation`
        if [[ "$prev" == "--" && "$last" == "lab-automation" ]]; then
            cat >/dev/null || true
            printf 'EUID=1000\nUSER=ubuntu\nOS_ID=ubuntu\nOS_VER=24.04\nHAS_TMUX=1\nNEEDS_PREP=1\nABS_REMOTE_DIR=%s\n' "$FAKE_REMOTE"
            return 0
        fi

        # Output presence probe: `ssh ... target bash -s -- <ABS_REMOTE_DIR>`
        if [[ "$prev" == "--" && "$last" == "$FAKE_REMOTE" ]]; then
            local probe_script
            probe_script="$(cat)"
            bash -c "$probe_script" _ "$FAKE_REMOTE"
            return $?
        fi

        # Execute the remote shell command directly against $FAKE_REMOTE on local filesystem!
        if [[ "$last" == *"./prep_host.sh"* ]]; then
            echo "RAN_PREP_HOST" >> "$SSH_LOG"
            return 0
        fi

        if [[ "$last" == *"./orchestrate.sh"* ]]; then
            # Replace orchestrate.sh invocation with a stub that records env + args, verifies staged tokens, and writes output/
            mkdir -p "$FAKE_REMOTE/output/student-kits" "$FAKE_REMOTE/output/instructor"
            chmod 700 "$FAKE_REMOTE/output" "$FAKE_REMOTE/output/student-kits" "$FAKE_REMOTE/output/instructor"
            printf 'ZIPDATA' > "$FAKE_REMOTE/output/student-kits/student01-kit.zip"
            chmod 600 "$FAKE_REMOTE/output/student-kits/student01-kit.zip"
            printf '"lab"\n' > "$FAKE_REMOTE/output/instructor/student-progress.csv"
            chmod 600 "$FAKE_REMOTE/output/instructor/student-progress.csv"

            # Verify staged pro-tokens file exists during execution!
            local staged_tok=""
            staged_tok="$(grep -oE "${FAKE_REMOTE}/\.tmp-pro-tokens\.[0-9]+" <<< "$last" | head -n 1 || true)"
            [[ -n "$staged_tok" && -f "$staged_tok" ]] || fail "Expected staged remote pro-tokens file during run: $last"
            [[ "$(stat -c %a "$staged_tok")" == "600" ]] || fail "Staged remote pro-tokens must have mode 600"
            assert_contains "$(cat "$staged_tok")" "ProTok0001"
            echo "RAN_ORCHESTRATE: $last" >> "$SSH_LOG"
            return 0
        fi

        eval "$last"
    }

    run_remote_orchestrate "ubuntu@203.0.113.50:2222" \
        -i "$TMP/partner_key" \
        --local-output "$LOCAL_PULL" \
        --cards --pro-tokens "$TMP/my-tokens.txt" >/dev/null

    log_txt="$(cat "$SSH_LOG")"
    assert_contains "$log_txt" "-p 2222"
    assert_contains "$log_txt" "-i $TMP/partner_key"
    assert_contains "$log_txt" "RAN_PREP_HOST"
    assert_contains "$log_txt" "-O exit ubuntu@203.0.113.50"
    assert_contains "$log_txt" "TB_HOST_ADDRESS=203.0.113.50"
    assert_contains "$log_txt" "TB_HOST_USER=ubuntu"
    assert_contains "$log_txt" './orchestrate.sh\ --cards\ --pro-tokens'

    # Temporary remote token file must be deleted right after execution!
    if compgen -G "${FAKE_REMOTE}/.tmp-pro-tokens.*" >/dev/null; then
        fail "Temporary remote pro-tokens file was not deleted!"
    fi

    # Local pulled deliverables & generated host helper must exist with 0700/0600 permissions!
    [[ -f "$LOCAL_PULL/student-kits/student01-kit.zip" ]] || fail "Pulled student01-kit.zip missing"
    [[ -x "$LOCAL_PULL/connect-host.sh" ]] || fail "Generated connect-host.sh must be executable"
    [[ "$(stat -c %a "$LOCAL_PULL")" == "700" ]] || fail "Local output root must be 0700"
    [[ "$(stat -c %a "$LOCAL_PULL/student-kits/student01-kit.zip")" == "600" ]] || fail "Pulled kit zip must be 0600"
    bash -n "$LOCAL_PULL/connect-host.sh"
    helper_help="$("$LOCAL_PULL/connect-host.sh")"
    assert_contains "$helper_help" "./connect-host.sh tunnel"
    assert_contains "$helper_help" "./connect-host.sh vm"

    # When remote output/ is deleted (e.g. Destroy ALL), --pull-only cleans up local mirror too.
    rm -rf -- "$FAKE_REMOTE/output"
    run_remote_orchestrate "ubuntu@203.0.113.50:2222" --local-output "$LOCAL_PULL" --pull-only >/dev/null
    [[ ! -d "$LOCAL_PULL" ]] || fail "Cleared remote output must also remove stale local output mirror"
)

# 5. CLI help wiring, caller-cwd path display, and relative path resolution.
(
    help_out="$("${REPO_ROOT}/orchestrate.sh" --help 2>&1)"
    assert_contains "$help_out" "--remote"
    rem_help="$("${REPO_ROOT}/orchestrate.sh" --remote --help 2>&1)"
    assert_contains "$rem_help" "--pull-only"
    assert_contains "$rem_help" "--ssh-key"
    assert_contains "$rem_help" "--tmux"

    # When invoked from SCRIPT_DIR, lab_display_path uses './'; from another directory, it uses '~/...' or absolute path.
    same_disp="$(LAB_CALLER_PWD="$SCRIPT_DIR" lab_display_path "${SCRIPT_DIR}/remote-outputs/host1")"
    [[ "$same_disp" == "./remote-outputs/host1" ]] || fail "Expected ./remote-outputs/host1, got $same_disp"
    other_disp="$(LAB_CALLER_PWD="/tmp" lab_display_path "${HOME}/lab-automation/remote-outputs/host1")"
    [[ "$other_disp" == "~/lab-automation/remote-outputs/host1" ]] || fail "Expected ~/lab-automation/remote-outputs/host1, got $other_disp"

    rel_resolved="$(LAB_CALLER_PWD="/tmp/caller-dir" lab_resolve_caller_path "keys/ubuntu.pem")"
    [[ "$rel_resolved" == "/tmp/caller-dir/keys/ubuntu.pem" ]] || fail "Expected relative path against LAB_CALLER_PWD, got $rel_resolved"
)

# 6. Remote tunnel card detection (--remote, Cloud NAT SSH_CONNECTION, LAN SSH_CONNECTION, local silent) and --tunnel execution.
(
    lxc() {
        case "$*" in
            "network get lxdbr0 ipv4.address") echo "10.214.88.1/24" ;;
            "network list --format csv") printf 'lxdbr0,bridge,YES\ndemo-uplink,bridge,YES\nlab-cmbr0,bridge,YES\n' ;;
            *) return 0 ;;
        esac
    }

    # Silent on purely local session:
    unset SSH_CONNECTION LAB_REMOTE_ACTIVE TB_HOST_ADDRESS
    local_hint="$(print_remote_tunnel_hint)"
    [[ -z "$local_hint" ]] || fail "Local session without SSH_CONNECTION must not print remote tunnel card"

    # --remote mode includes one-line --tunnel, sshuttle with --ssh-cmd, SOCKS5, and writes tunnel-access.txt (0600):
    LAB_OVERVIEW_DIR="$TMP/tun-ref-out"
    rem_hint="$(
        LAB_OVERVIEW_DIR="$TMP/tun-ref-out" \
        LAB_REMOTE_ACTIVE=1 \
        LAB_REMOTE_SSH_TARGET="ubuntu@ec2.example.com" \
        LAB_REMOTE_SSH_KEY_HINT="~/Downloads/ubuntu.pem" \
        LAB_REMOTE_SSH_PORT="2222" \
        LAB_REMOTE_JUMP="jump@bastion.example.com:2200" \
        LAB_REMOTE_JUMP_KEY_HINT="~/Downloads/bastion.pem" \
        LAB_REMOTE_CLI_CMD="lab-automation" \
        print_remote_tunnel_hint
    )"
    assert_contains "$rem_hint" "lab-automation --remote ubuntu@ec2.example.com -p 2222 -i ~/Downloads/ubuntu.pem -J jump@bastion.example.com:2200 --jump-key ~/Downloads/bastion.pem --tunnel"
    assert_contains "$rem_hint" "ProxyCommand='ssh -p 2200 -i ~/Downloads/bastion.pem -o IdentitiesOnly=yes -W %h:%p jump@bastion.example.com'"
    assert_contains "$rem_hint" "Saved reference"
    [[ -f "$TMP/tun-ref-out/tunnel-access.txt" ]] || fail "Expected persistent tunnel-access.txt"
    [[ "$(stat -c %a "$TMP/tun-ref-out/tunnel-access.txt")" == "600" ]] || fail "tunnel-access.txt must be mode 600"
    assert_contains "$(cat "$TMP/tun-ref-out/tunnel-access.txt")" "10.214.88.0/24 172.30.0.0/16 172.31.0.0/16"

    # Direct SSH from public IP into NAT'd cloud VM (e.g. EC2 172.31.x.x) uses <SERVER_PUBLIC_IP> placeholder:
    nat_hint="$(USER=ubuntu SSH_CONNECTION="198.51.100.10 54321 172.31.12.34 22" print_remote_tunnel_hint)"
    assert_contains "$nat_hint" "sshuttle -r ubuntu@<SERVER_PUBLIC_IP> 10.214.88.0/24 172.30.0.0/16 172.31.0.0/16"

    # Direct SSH over LAN/VPN (private client -> private server) uses the server IP directly:
    lan_hint="$(USER=ubuntu SSH_CONNECTION="10.10.1.5 54321 10.10.2.20 2222" print_remote_tunnel_hint)"
    assert_contains "$lan_hint" "sshuttle --ssh-cmd \"ssh -p 2222\" -r ubuntu@10.10.2.20 10.214.88.0/24 172.30.0.0/16 172.31.0.0/16"

    # Simulated `--remote ... --tunnel` executes the real discovery probe script and invokes sshuttle / ssh -D:
    mkdir -p "$TMP/fake-xdg/lab-automation/cluster-manager" "$TMP/fake-bin"
    printf 'SUBNET_PREFIX=172.31.0\n' > "$TMP/fake-xdg/lab-automation/cluster-manager/settings.env"
    cat > "$TMP/fake-bin/lxc" <<'FAKE_LXC'
#!/usr/bin/env bash
case "$*" in
    "network list --format csv") printf 'lxdbr0,bridge,YES\nlab-cmbr0,bridge,YES\n' ;;
    "network get lxdbr0 ipv4.address") echo "10.214.88.1/24" ;;
    "list --project default --format json")
        cat <<'JSON'
[{"name":"demo-microcloud-node-1","status":"Running","state":{"network":{"enp5s0":{"addresses":[{"family":"inet","scope":"global","address":"10.214.88.12"}]}}}}]
JSON
        ;;
esac
FAKE_LXC
    chmod 0755 "$TMP/fake-bin/lxc"
    printf 'DUMMY_KEY\n' > "$TMP/tun_key"
    chmod 600 "$TMP/tun_key"
    ssh() {
        local args=("$@")
        [[ "$*" == *"-O exit"* ]] && return 0
        local last="${args[${#args[@]}-1]}"
        local prev="${args[${#args[@]}-2]:-}"
        if [[ "$prev" == "--" && "$last" == "lab-automation" ]]; then
            cat >/dev/null || true
            printf 'EUID=1000\nUSER=ubuntu\nOS_ID=ubuntu\nOS_VER=24.04\nHAS_TMUX=1\nNEEDS_PREP=0\nABS_REMOTE_DIR=/home/ubuntu/lab-automation\n'
            return 0
        fi
        if [[ "$prev" == "--" && "$last" == "--discover-tunnel" ]]; then
            local disc_script
            disc_script="$(cat)"
            XDG_STATE_HOME="$TMP/fake-xdg" PATH="$TMP/fake-bin:$PATH" bash -c "$disc_script"
            return $?
        fi
        if [[ "$*" == *"-D 127.0.0.1:1080"* ]]; then
            echo "STARTED_SOCKS: $*"
            return 0
        fi
        return 0
    }
    sshuttle() {
        echo "STARTED_SSHUTTLE: $*"
    }

    tun_out="$(run_remote_orchestrate "ubuntu@203.0.113.50:2222" -i "$TMP/tun_key" --tunnel)"
    assert_contains "$tun_out" "https://10.214.88.12:8443"
    assert_contains "$tun_out" "https://172.31.0.220"
    assert_contains "$tun_out" "STARTED_SSHUTTLE:"
    assert_contains "$tun_out" "-r ubuntu@203.0.113.50 10.214.88.0/24 172.31.0.0/16"

    socks_out="$(run_remote_orchestrate "ubuntu@203.0.113.50:2222" -i "$TMP/tun_key" --tunnel --socks)"
    assert_contains "$socks_out" "STARTED_SOCKS:"
    assert_contains "$socks_out" "-D 127.0.0.1:1080"

    # Dual-key bastion (--jump + --jump-key) wires OpenSSH ProxyCommand (-W %h:%p) for both sshuttle and connect-host.sh:
    printf 'BASTION_KEY\n' > "$TMP/bastion_key"
    chmod 600 "$TMP/bastion_key"
    jk_rc=0
    run_remote_orchestrate "ubuntu@10.50.0.20" --jump-key "$TMP/bastion_key" --tunnel >/dev/null 2>&1 || jk_rc=$?
    [[ "$jk_rc" == "1" ]] || fail "--jump-key without -J must fail with rc=1"

    dual_out="$(run_remote_orchestrate "ubuntu@10.50.0.20" -J "jumpuser@bastion.example.com:2202" --jump-key "$TMP/bastion_key" -i "$TMP/tun_key" --tunnel)"
    assert_contains "$dual_out" "ProxyCommand=ssh"
    assert_contains "$dual_out" "2202"
    assert_contains "$dual_out" "$TMP/bastion_key"
    assert_contains "$dual_out" "jumpuser@bastion.example.com"

    mkdir -p "$TMP/dual-helper"
    remote_write_host_helper "$TMP/dual-helper" "ubuntu@10.50.0.20" "22" "$TMP/tun_key" "jumpuser@bastion.example.com:2202" "$TMP/bastion_key"
    bash -n "$TMP/dual-helper/connect-host.sh"
    assert_contains "$(cat "$TMP/dual-helper/connect-host.sh")" "--jump-key"
    assert_contains "$(cat "$TMP/dual-helper/connect-host.sh")" "-W %h:%p"
)

echo "PASS: --remote target parsing, clean bundle streaming, auto-prep, token staging, tunnel discovery, and local output sync"
