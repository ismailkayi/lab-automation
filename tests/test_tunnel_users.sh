#!/bin/bash
# Unit & integration tests for per-participant OS SSH tunnel account automation
# (scripts/tunnel_users.sh, student card/kit HOST_USER injection, and teardown cleanup).
# shellcheck disable=SC2034
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
export LAB_OUTPUT_DIR="$TMP/output"
export TUNNEL_USERS_STATE_DIR="$TMP/tunnel-state"

# shellcheck source=../orchestrate.sh
source "${REPO_ROOT}/orchestrate.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "Expected '$2' in: $1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "Did not expect '$2' in: $1"; }
lxc() { fail "Unexpected real LXD call: $*"; }

# Simulated host /etc/passwd and group database in $TMP so zero real sudo/useradd calls occur!
FAKE_PASSWD="$TMP/fake-passwd"
FAKE_GROUPS="$TMP/fake-groups"
SUDO_LOG="$TMP/sudo-calls.log"
FAKE_ROOT="$TMP/fake-home-root"
mkdir -p "$FAKE_ROOT"
: > "$FAKE_PASSWD"
: > "$FAKE_GROUPS"
: > "$SUDO_LOG"

SSH_KEY_PATH="$TMP/id_rsa_lab"
ssh-keygen -t ed25519 -f "$SSH_KEY_PATH" -N "" -q

tunnel_users_passwd_entry() {
    local u="$1"
    awk -F: -v u="$u" '$1 == u {print; exit}' "$FAKE_PASSWD"
}

tunnel_users_user_groups() {
    local u="$1" g=""
    g="$(awk -F: -v u="$u" '$1 == u {print $2; exit}' "$FAKE_GROUPS")"
    echo "${g:-$u}"
}

getent() {
    if [[ "${1:-}" == "passwd" ]]; then
        if [[ -n "${2:-}" ]]; then
            tunnel_users_passwd_entry "$2"
        else
            cat "$FAKE_PASSWD"
        fi
        return 0
    fi
    command getent "$@"
}

ps() { return 0; }

sudo() {
    echo "SUDO: $*" >> "$SUDO_LOG"
    case "${1:-}" in
        useradd)
            # Parse: useradd -m -s /bin/bash -c COMMENT USER
            local last="${!#}" cmt="" idx=1
            while (( idx <= $# )); do
                if [[ "${!idx}" == "-c" ]]; then
                    idx=$((idx + 1))
                    cmt="${!idx}"
                fi
                idx=$((idx + 1))
            done
            local next_uid=$(( 2000 + $(wc -l < "$FAKE_PASSWD") ))
            local hdir="/home/${last}"
            mkdir -p "${FAKE_ROOT}${hdir}"
            printf '%s:x:%d:%d:%s:%s:/bin/bash\n' "$last" "$next_uid" "$next_uid" "$cmt" "$hdir" >> "$FAKE_PASSWD"
            printf '%s:%s\n' "$last" "$last" >> "$FAKE_GROUPS"
            ;;
        passwd | usermod | chown | chmod | kill)
            return 0
            ;;
        install)
            # install -d -m 0700 -o u -g u /home/u/.ssh
            local target_dir="${!#}"
            mkdir -p "${FAKE_ROOT}${target_dir}"
            chmod 0700 "${FAKE_ROOT}${target_dir}"
            ;;
        tee)
            local target_file="${!#}"
            cat > "${FAKE_ROOT}${target_file}"
            chmod 0600 "${FAKE_ROOT}${target_file}"
            ;;
        userdel)
            local del_user="${!#}"
            grep -Ev "^${del_user}:" "$FAKE_PASSWD" > "${FAKE_PASSWD}.tmp" || true
            mv -f "${FAKE_PASSWD}.tmp" "$FAKE_PASSWD"
            grep -Ev "^${del_user}:" "$FAKE_GROUPS" > "${FAKE_GROUPS}.tmp" || true
            mv -f "${FAKE_GROUPS}.tmp" "$FAKE_GROUPS"
            rm -rf -- "${FAKE_ROOT}/home/${del_user}"
            ;;
        *)
            fail "Unexpected sudo command in test: $*"
            ;;
    esac
}

# 1. Reserved / invalid usernames & current operator protection.
for bad in "" "root" "ubuntu" "lxd" "admin" "sshd" "postgres" "1bad" "bad;name" "${USER:-$(id -un)}"; do
    if tunnel_users_ensure_one "$bad" "ssh-ed25519 AAAATEST" >/dev/null 2>&1; then
        fail "Expected reserved/invalid username '$bad' to be rejected"
    fi
done

# 2. Pre-existing non-managed OS user (and privileged group member) must NEVER be modified or deleted!
printf 'alice01:x:1500:1500:Regular Human Engineer:/home/alice01:/bin/bash\n' >> "$FAKE_PASSWD"
printf 'alice01:alice01\n' >> "$FAKE_GROUPS"
if tunnel_users_ensure_one "alice01" "ssh-ed25519 AAAATEST" >/dev/null 2>&1; then
    fail "Pre-existing non-managed user alice01 must not be modified"
fi
if tunnel_users_remove_one "alice01" >/dev/null 2>&1; then
    fail "Pre-existing non-managed user alice01 must not be removed"
fi
[[ -n "$(tunnel_users_passwd_entry alice01)" ]] || fail "alice01 must still exist untouched"

# Even if a user has the GECOS tag, if someone added them to 'lxd' or 'sudo', safety check blocks!
printf 'rogue01:x:1501:1501:%s:/home/rogue01:/bin/bash\n' "$TUNNEL_USERS_COMMENT_TAG" >> "$FAKE_PASSWD"
printf 'rogue01:rogue01 lxd\n' >> "$FAKE_GROUPS"
if tunnel_users_is_managed "rogue01"; then
    fail "Account in 'lxd' group must never pass tunnel_users_is_managed"
fi

# 3. Create range (student01..student03), verify authorized_keys, idempotent rerun, and card/kit injection.
tunnel_users_create_range "student" 3 >/dev/null
mapfile -t listed < <(tunnel_users_list)
[[ "${listed[*]}" == "student01 student02 student03" ]] || fail "Expected student01..03, got: ${listed[*]}"

pub_expected="$(cat "${SSH_KEY_PATH}.pub")"
for u in student01 student02 student03; do
    auth_file="${FAKE_ROOT}/home/${u}/.ssh/authorized_keys"
    [[ -f "$auth_file" ]] || fail "Missing authorized_keys for $u"
    [[ "$(cat "$auth_file")" == "$pub_expected" ]] || fail "authorized_keys mismatch for $u"
done

# Idempotent rerun must NOT call `useradd` a second time!
before_useradds="$(grep -c '^SUDO: useradd ' "$SUDO_LOG" || true)"
tunnel_users_create_range "student" 3 >/dev/null
after_useradds="$(grep -c '^SUDO: useradd ' "$SUDO_LOG" || true)"
[[ "$before_useradds" == "$after_useradds" ]] || fail "Idempotent rerun must not invoke useradd again"

# 4. Verify tb_write_access_cards injects each student's managed tunnel account into their card & kit
#    (even when TB_HOST_USER=ubuntu is set by --remote!), while non-managed labs fall back to TB_HOST_USER.
(
    TRAINING_ACCESS_DIR="$TMP/cards-out"
    TRAINING_CARDS_DIR="$TRAINING_ACCESS_DIR/student-cards"
    TRAINING_INSTRUCTOR_SUMMARY="$TRAINING_ACCESS_DIR/instructor/instructor-summary.txt"
    CM_STATE_DIR="$TMP/no-cm"
    LANDSCAPE_SETTINGS="$TMP/no-ls.env"
    COS_SETTINGS="$TMP/no-cos.env"
    COS_ACCESS="$TMP/no-cos-access.env"
    MAAS_SETTINGS="$TMP/no-maas.env"
    MAAS_ACCESS="$TMP/no-maas-access.env"

    lab_overview_list_labs() {
        cat <<'EOF'
student01 student01_training-microcloud microcloud training
student04 student04_training-microcloud microcloud training
EOF
    }
    lab_overview_nodes() {
        case "$1" in
            student01-training-microcloud-) echo "node-1|RUNNING|10.10.10.11" ;;
            student04-training-microcloud-) echo "node-1|RUNNING|10.10.10.41" ;;
        esac
    }
    get_microcloud_uplink_cidr() { echo "172.30.1.0/24"; }
    tb_detect_mgmt_cidr() { echo "10.10.10.0/24"; }

    TB_HOST_USER="ubuntu" TB_HOST_ADDRESS="198.51.100.25" tb_write_access_cards

    # student01 has a managed tunnel user -> card & connect.sh/ps1 must use student01@198.51.100.25!
    card1="$(cat "$TRAINING_CARDS_DIR/student01.txt")"
    assert_contains "$card1" "student01@198.51.100.25"
    assert_not_contains "$card1" "ubuntu@198.51.100.25"

    kit1_sh="$(python3 -c 'import sys, zipfile; z=zipfile.ZipFile(sys.argv[1]); print(z.read("student01-kit/connect.sh").decode())' "$(tb_kits_dir)/student01-kit.zip")"
    kit1_ps1="$(python3 -c 'import sys, zipfile; z=zipfile.ZipFile(sys.argv[1]); print(z.read("student01-kit/connect.ps1").decode())' "$(tb_kits_dir)/student01-kit.zip")"
    assert_contains "$kit1_sh" "HOST_USER=student01"
    assert_contains "$kit1_ps1" "\$HostUser = 'student01'"

    # student04 does NOT have a managed tunnel user -> falls back cleanly to ubuntu@198.51.100.25!
    card4="$(cat "$TRAINING_CARDS_DIR/student04.txt")"
    assert_contains "$card4" "ubuntu@198.51.100.25"

    # Instructor summary keeps the instructor's own SSH account (ubuntu@198.51.100.25).
    assert_contains "$(cat "$TRAINING_INSTRUCTOR_SUMMARY")" "ubuntu@198.51.100.25"
)

# 5. CLI subcommands: status, sync, remove <single>, remove all.
status_out="$(tunnel_users_cli status)"
assert_contains "$status_out" "Managed Tunnel Accounts"
assert_contains "$status_out" "student01"
assert_contains "$status_out" "no sudo/lxd"

tunnel_users_cli remove student02 >/dev/null
mapfile -t after_single < <(tunnel_users_list)
[[ "${after_single[*]}" == "student01 student03" ]] || fail "Expected student01 student03 after single remove, got: ${after_single[*]}"

tunnel_users_cli remove all >/dev/null
mapfile -t after_all < <(tunnel_users_list)
[[ "${#after_all[@]}" == "0" ]] || fail "Expected 0 managed accounts after remove all, got: ${after_all[*]}"
[[ -n "$(tunnel_users_passwd_entry alice01)" ]] || fail "alice01 must remain untouched after remove all"

echo "PASS: isolated student SSH tunnel accounts, safety guards, card/kit user injection, and teardown"
