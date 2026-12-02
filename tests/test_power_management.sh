#!/bin/bash
# Tests for Menu 13 > 3 (Start / Stop Environments) and --start / --stop CLI controls.
# shellcheck disable=SC2034
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../orchestrate.sh
source "${REPO_ROOT}/orchestrate.sh"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "Expected '$2' in: $1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "Did not expect '$2' in: $1"; }

setup_power_fixture() {
    : > "$TMP/calls"
    PKG_CACHE_SETTINGS="$TMP/missing-pkg-cache.env"
    cat > "$TMP/states" <<'EOF'
student01-training-microcloud-node-1,RUNNING
student01-training-microcloud-node-2,RUNNING
student02-training-microcloud-node-1,STOPPED
student02-training-microcloud-node-2,RUNNING
other-microcloud-node-1,RUNNING
lab-cluster-manager,RUNNING
lab-landscape,RUNNING
lab-landscape-client-2404,RUNNING
lab-cos,STOPPED
lab-maas,RUNNING
EOF

    tofu() {
        [[ "$*" == "workspace list" ]] || fail "Unexpected OpenTofu call: $*"
        printf '  default\n  student01_training-microcloud\n  student02_training-microcloud\n  other_microcloud\n'
    }
    cm_installed() { return 0; }
    cos_installed() { return 0; }
    maas_installed() { return 0; }
    cos_saved_profile() { echo "training"; }
    maas_saved_profile() { echo "training"; }
    landscape_saved_profile() { echo "demo"; }
    landscape_instances() { printf 'lab-landscape\nlab-landscape-client-2404\n'; }
    landscape_status() {
        awk -F, -v n="$1" '$1 == n {print $2}' "$TMP/states"
    }

    set_state() {
        local inst="${1#local:}" new_state="$2"
        awk -F, -v OFS=, -v n="$inst" -v s="$new_state" '$1 == n {$2 = s} {print}' "$TMP/states" > "$TMP/states.next"
        mv "$TMP/states.next" "$TMP/states"
    }

    lxc() {
        local args=("$@")
        [[ "${args[0]:-}" == "--project" ]] && args=("${args[@]:2}")
        case "${args[0]:-}" in
            info)
                local inst="${args[1]#local:}"
                grep -q "^${inst}," "$TMP/states"
                return $?
                ;;
            list)
                local pat="${args[1]#local:}" flag="${args[3]:-ns}"
                pat="${pat#^}"; pat="${pat%\$}"
                if [[ "$flag" == "s" ]]; then
                    awk -F, -v p="$pat" '$1 == p {print $2}' "$TMP/states"
                else
                    awk -F, -v p="$pat" 'index($1, p) == 1 {print $1 "," $2}' "$TMP/states"
                fi
                return 0
                ;;
            start)
                echo "start ${args[1]}" >> "$TMP/calls"
                set_state "${args[1]}" "RUNNING"
                return 0
                ;;
            stop)
                local target="${args[${#args[@]}-1]}"
                echo "stop ${target}" >> "$TMP/calls"
                set_state "$target" "STOPPED"
                return 0
                ;;
            *)
                fail "Unexpected lxc call: $*"
                ;;
        esac
    }
}

# 1. Interactive menu shows RUNNING / PARTIAL / STOPPED states, toggles single lab & Landscape order.
(
    setup_power_fixture
    # Item 2 (student02 PARTIAL 1/2 up) -> 1 (Start) starts only stopped node-1;
    # Item 5 (Landscape demo) -> 2 (Stop) stops client before server; then 0 exits.
    output="$(power_management_menu <<< $'2\n1\n5\n2\n0' 2>&1)" || fail "power_management_menu failed: $output"
    assert_contains "$output" "student01_training-microcloud"
    assert_contains "$output" "RUNNING (2/2)"
    assert_contains "$output" "PARTIAL (1/2 up)"
    assert_contains "$output" "COS Lite training (lab-cos)"
    assert_contains "$output" "STOPPED (0/1)"
    calls="$(cat "$TMP/calls")"
    [[ "$calls" == $'start local:student02-training-microcloud-node-1\nstop local:lab-landscape-client-2404\nstop local:lab-landscape' ]] ||
        fail "Unexpected start/stop calls: $calls"
)

# 2. Prefix stop ('p' -> 'student' -> 2) stops only student* workspaces, leaving other_microcloud untouched.
(
    setup_power_fixture
    output="$(power_management_menu <<< $'p\nstudent\n2\n0' 2>&1)" || fail "Prefix stop failed: $output"
    calls="$(cat "$TMP/calls")"
    assert_contains "$calls" "stop local:student01-training-microcloud-node-1"
    assert_contains "$calls" "stop local:student01-training-microcloud-node-2"
    assert_contains "$calls" "stop local:student02-training-microcloud-node-2"
    assert_not_contains "$calls" "student02-training-microcloud-node-1"
    assert_not_contains "$calls" "other-microcloud"
    assert_not_contains "$calls" "lab-cluster-manager"
)

# 3. CLI power_cli_control: 'stop all' stops workspaces before shared services; 'start all' starts services first.
(
    setup_power_fixture
    power_cli_control stop all >/dev/null
    calls="$(cat "$TMP/calls")"
    ws_pos="${calls%%stop local:other-microcloud-node-1*}"
    cm_pos="${calls%%stop local:lab-cluster-manager*}"
    (( ${#ws_pos} < ${#cm_pos} )) || fail "stop all must stop labs before shared services: $calls"

    : > "$TMP/calls"
    power_cli_control start all >/dev/null
    calls="$(cat "$TMP/calls")"
    cm_pos="${calls%%start local:lab-cluster-manager*}"
    ws_pos="${calls%%start local:student01-training-microcloud-node-1*}"
    (( ${#cm_pos} < ${#ws_pos} )) || fail "start all must start shared services before labs: $calls"
)

echo "PASS: per-lab, prefix and service Start/Stop power management and dependency order"
