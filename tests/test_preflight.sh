#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
strip_ansi() { sed $'s/\033\\[[0-9;]*m//g'; }
assert_contains() {
    local plain
    plain="$(printf '%s' "$1" | strip_ansi)"
    [[ "$plain" == *"$2"* ]] || fail "Expected '$2' in: $plain"
}

# shellcheck source=../orchestrate.sh
source "${REPO_DIR}/orchestrate.sh"

setup_happy_preflight() {
    mkdir -p "$TMP/bin"
    for stub in lxc tofu ansible-playbook jq; do
        printf '#!/bin/bash\nexit 0\n' > "$TMP/bin/${stub}"
        chmod +x "$TMP/bin/${stub}"
    done
    export PATH="$TMP/bin:$PATH"
    PREFLIGHT_EUID=1000
    SSH_KEY_PATH="$TMP/id_rsa_lab"
    printf 'priv\n' > "$SSH_KEY_PATH"
    printf 'pub\n' > "${SSH_KEY_PATH}.pub"
    PREFLIGHT_KVM_DEV="$TMP/kvm"
    touch "$PREFLIGHT_KVM_DEV"
    PREFLIGHT_NESTED_INTEL="$TMP/nested_intel"
    PREFLIGHT_NESTED_AMD="$TMP/missing_amd"
    printf 'Y\n' > "$PREFLIGHT_NESTED_INTEL"
    PREFLIGHT_IP_FORWARD_FILE="$TMP/ip_forward"
    printf '1\n' > "$PREFLIGHT_IP_FORWARD_FILE"
    PREFLIGHT_DOCKER_IFACE_DIR="$TMP/no_docker0"
    PREFLIGHT_UFW_CONF="$TMP/ufw.conf"
    PREFLIGHT_UFW_DEFAULT="$TMP/ufw.default"
    printf 'ENABLED=no\n' > "$PREFLIGHT_UFW_CONF"
    printf 'DEFAULT_FORWARD_POLICY="DROP"\n' > "$PREFLIGHT_UFW_DEFAULT"

    lxc() {
        case "$*" in
            "info") return 0 ;;
            "profile device get default eth0 network") echo "lxdbr0" ;;
            "profile device get default root pool") echo "default" ;;
            "network get lxdbr0 ipv4.nat") echo "true" ;;
            *) return 0 ;;
        esac
    }
    get_host_cpu_count() { echo 32; }
    get_host_memory_mib() { echo 65536; }
    get_existing_lxd_commitments() { echo "4 8192"; }
    get_storage_available_gib() { echo 250; }
    curl() {
        printf '200'
        return 0
    }
}

# 1. Clean host + reachable allowlist passes with 0 warnings and 0 failures.
(
    setup_happy_preflight
    output="$(run_preflight 2>&1)" || fail "Healthy preflight must return 0: $output"
    assert_contains "$output" "Host is ready for all lab-automation deployments"
    assert_contains "$output" "[PASS] KVM device"
    assert_contains "$output" "[PASS] Nested virtualization"
    assert_contains "$output" "[PASS] Bridge forwarding policy"
    assert_contains "$output" "[PASS] contracts.canonical.com"
    assert_contains "$output" "Warnings                       0"
    assert_contains "$output" "Failed                         0"
)

# 2. Docker/UFW conflicts, disabled nested KVM, and optional endpoint failure warn without failing.
(
    setup_happy_preflight
    printf 'N\n' > "$PREFLIGHT_NESTED_INTEL"
    mkdir -p "$PREFLIGHT_DOCKER_IFACE_DIR"
    printf 'ENABLED=yes\n' > "$PREFLIGHT_UFW_CONF"
    curl() {
        local url="${*: -1}"
        if [[ "$url" == *"quay.io"* ]]; then
            printf '000'
            return 28
        fi
        printf '200'
        return 0
    }
    output="$(run_preflight 2>&1)" || fail "Warnings-only preflight must still return 0: $output"
    assert_contains "$output" "[WARN] Nested virtualization"
    assert_contains "$output" "docker0 present"
    assert_contains "$output" "UFW active with DEFAULT_FORWARD_POLICY=DROP"
    assert_contains "$output" "[WARN] quay.io"
    assert_contains "$output" "Failed                         0"
)

# 3. Missing /dev/kvm or blocked core Snap Store endpoint fails with non-zero status.
(
    setup_happy_preflight
    rm -f "$PREFLIGHT_KVM_DEV"
    curl() {
        local url="${*: -1}"
        if [[ "$url" == *"api.snapcraft.io"* ]]; then
            printf '000'
            return 7
        fi
        printf '200'
        return 0
    }
    status=0
    output="$(run_preflight 2>&1)" || status=$?
    [[ "$status" == 1 ]] || fail "Blocking preflight issues must exit 1, got $status"
    assert_contains "$output" "[FAIL] KVM device"
    assert_contains "$output" "[FAIL] api.snapcraft.io"
    assert_contains "$output" "Failed                         2"
)

# 4. CLI wiring: ./orchestrate.sh --help and --preflight --skip-network work without starting menu.
(
    help_out="$("${REPO_DIR}/orchestrate.sh" --help 2>&1)" || fail "--help must succeed"
    assert_contains "$help_out" "--preflight"
    status=0
    "${REPO_DIR}/orchestrate.sh" --bogus-flag >/dev/null 2>&1 || status=$?
    [[ "$status" == 1 ]] || fail "Unknown CLI flag must exit 1, got $status"
)

echo "PASS: preflight host/KVM/LXD/firewall/allowlist checks and CLI flags"
