#!/bin/bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../orchestrate.sh
source "${REPO_ROOT}/orchestrate.sh"

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

assert_equal() {
    local expected="$1"
    local actual="$2"
    local description="$3"

    [[ "$actual" == "$expected" ]] || fail "${description}: expected '${expected}', got '${actual}'"
}

assert_equal "172.28.44.19" "$(cidr_host_address "172.28.44.0/24" 19)" "CIDR host allocation"

validate_microcloud_cidr "172.28.44.0/24" 10 \
    || fail "a /24 should support ten MicroCloud node addresses"
validate_microcloud_cidr "10.10.0.0/28" 3 \
    || fail "a /28 should support three MicroCloud node addresses"

if validate_microcloud_cidr "10.10.0.1/24" 3 >/dev/null 2>&1; then
    fail "a CIDR with host bits set must be rejected"
fi
if validate_microcloud_cidr "10.10.0.0/28" 10 >/dev/null 2>&1; then
    fail "a subnet without enough node addresses must be rejected"
fi
if validate_microcloud_cidr "2001:db8::/64" 3 >/dev/null 2>&1; then
    fail "an IPv6 subnet must be rejected"
fi

subnets_overlap "172.28.44.0/24" "172.28.44.128/25" \
    || fail "overlapping subnets were not detected"
if subnets_overlap "172.28.44.0/24" "172.29.44.0/24"; then
    fail "separate subnets were reported as overlapping"
fi

list_host_ipv4_subnets() {
    printf '%s\n' "10.20.0.0/16" "192.168.50.0/24"
}

assert_microcloud_subnet_available "172.28.44.0/24" "test plane" \
    || fail "an unused subnet was reported as unavailable"
if assert_microcloud_subnet_available "10.20.30.0/24" "test plane" >/dev/null; then
    fail "a host-overlapping subnet was reported as available"
fi

uplink_name="$(resolve_microcloud_uplink_network_name "demo_microcloud")"
ovn_name="$(resolve_microcloud_plane_network_name "demo_microcloud" "ovn")"
ceph_name="$(resolve_microcloud_plane_network_name "demo_microcloud" "ceph")"

[[ "$uplink_name" =~ ^mc-demo-[0-9a-f]{4}-up$ ]] \
    || fail "uplink network name is not LXD-safe and deterministic"
assert_equal "${uplink_name%-up}-ov" "$ovn_name" "OVN network name"
assert_equal "${uplink_name%-up}-ce" "$ceph_name" "Ceph network name"
(( ${#uplink_name} <= 15 )) || fail "uplink network name exceeds the LXD limit"
(( ${#ovn_name} <= 15 )) || fail "OVN network name exceeds the LXD limit"
(( ${#ceph_name} <= 15 )) || fail "Ceph network name exceeds the LXD limit"

mapfile -t generated_labs < <(generate_batch_lab_names "student" 12 "microcloud")
assert_equal "student01 student01_microcloud inventory_student01_microcloud.yaml" "${generated_labs[0]}" "first batch lab name"
assert_equal "student12 student12_microcloud inventory_student12_microcloud.yaml" "${generated_labs[11]}" "last batch lab name"
assert_equal "8" "$(normalize_decimal "08")" "leading-zero decimal normalization"
if normalize_decimal "8labs" >/dev/null 2>&1; then
    fail "non-numeric batch input must be rejected"
fi
assert_equal "8" "$(cpu_limit_to_count "8")" "numeric CPU limit"
assert_equal "6" "$(cpu_limit_to_count "0-3,6,8")" "CPU set limit"
assert_equal "12288" "$(memory_limit_to_mib "12GiB")" "GiB memory conversion"
assert_equal "4096" "$(memory_limit_to_mib "4096MiB")" "MiB memory conversion"

scenario="microcloud"
DEPLOYMENT_MODE="full"
MICROCLOUD_NODE_COUNT=3
MICROCLOUD_NODE_CPU=8
MICROCLOUD_NODE_MEMORY_MB=12288
MICROCLOUD_ROOT_DISK_GIB=40
MICROCLOUD_CEPH_DISK_GIB=50
MICROCLOUD_LOCAL_DISK_GIB=20
assert_equal "36 288 442368 3240" "$(get_batch_resource_request 12)" "full MicroCloud batch resources"
DEPLOYMENT_MODE="training"
assert_equal "36 288 442368 3960" "$(get_batch_resource_request 12)" "training MicroCloud batch resources"
DEPLOYMENT_MODE="full"

deleted_network=""
mock_owner="another_workspace"
mock_network_exists=true
lxc() {
    if [[ "$1 $2 $3" == "config device get" ]]; then
        if [[ "$5" == "eth1" && "$6" == "hwaddr" ]]; then
            echo "02:00:aa:bb:cc:dd"
        fi
        return 0
    fi
    if [[ "$1" == "exec" ]]; then
        cat <<'EOF'
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 link/loopback 00:00:00:00:00:00
2: enp6s0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 link/ether 02:00:aa:bb:cc:dd
EOF
        return 0
    fi
    if [[ "$1 $2" == "network show" ]]; then
        [[ "$mock_network_exists" == true ]]
        return
    fi
    if [[ "$1 $2" == "network get" ]]; then
        if [[ "${4:-}" == "user.lab-automation.cidr" ]]; then
            echo "${mock_cidr:-}"
        else
            echo "$mock_owner"
        fi
        return 0
    fi
    if [[ "$1 $2" == "network create" ]]; then
        created_network_args="$*"
        return 0
    fi
    if [[ "$1 $2" == "network delete" ]]; then
        deleted_network="$3"
        return 0
    fi
    fail "unexpected mocked lxc command: $*"
}

assert_equal "enp6s0" "$(get_guest_interface_for_device "demo-node-1" "eth1")" "guest interface MAC mapping"

mock_network_exists=false
delete_owned_microcloud_network "mc-missing-up" "demo_workspace" >/dev/null \
    || fail "a missing network must be a successful cleanup no-op"
assert_equal "" "$deleted_network" "missing network cleanup"

mock_network_exists=true
delete_owned_microcloud_network "mc-demo-test-up" "demo_workspace" >/dev/null
assert_equal "" "$deleted_network" "unowned network cleanup"

mock_owner="demo_workspace"
delete_owned_microcloud_network "mc-demo-test-up" "demo_workspace" >/dev/null
assert_equal "mc-demo-test-up" "$deleted_network" "owned network cleanup"

assert_equal "172.30.44.1/24" "$(microcloud_uplink_gateway "172.30.44.0/24")" "uplink gateway"
assert_equal "172.30.44.100-172.30.44.200" "$(microcloud_uplink_ovn_range "172.30.44.0/24")" "uplink OVN range"
assert_equal "172.30.44.224/27" "$(microcloud_uplink_forward_routes "172.30.44.0/24")" "uplink forward routes"

mock_network_exists=false
first_uplink="$(resolve_microcloud_uplink_cidr "student01_microcloud")"
[[ "$first_uplink" =~ ^172\.30\.[0-9]+\.0/24$ ]] || fail "new labs must get a /24 from the uplink pool, got '${first_uplink}'"
assert_equal "$first_uplink" "$(resolve_microcloud_uplink_cidr "student01_microcloud")" "deterministic uplink allocation"
second_uplink="$(resolve_microcloud_uplink_cidr "student01_microcloud" "$first_uplink")"
[[ "$second_uplink" =~ ^172\.30\.[0-9]+\.0/24$ && "$second_uplink" != "$first_uplink" ]] \
    || fail "a reserved uplink subnet must be skipped"
list_host_ipv4_subnets() {
    printf '%s\n' "10.20.0.0/16" "192.168.50.0/24" "$first_uplink"
}
[[ "$(resolve_microcloud_uplink_cidr "student01_microcloud")" != "$first_uplink" ]] \
    || fail "an uplink subnet used by another lab must be skipped"
list_host_ipv4_subnets() {
    printf '%s\n' "10.20.0.0/16" "192.168.50.0/24"
}

mock_network_exists=true
mock_owner="student01_microcloud"
mock_cidr="172.30.9.0/24"
assert_equal "172.30.9.0/24" "$(resolve_microcloud_uplink_cidr "student01_microcloud")" "existing uplink subnet reuse"
mock_cidr=""
assert_equal "" "$(resolve_microcloud_uplink_cidr "student01_microcloud")" "legacy IP-free uplink stays without a subnet"

mock_network_exists=false
created_network_args=""
ensure_owned_microcloud_network "mc-stud-ab12-up" "student01_microcloud" "ovn-uplink" "172.30.9.0/24" >/dev/null
for expected_arg in "ipv4.address=172.30.9.1/24" "ipv4.nat=true" "ipv4.dhcp=false" "ipv6.address=none" "user.lab-automation.cidr=172.30.9.0/24"; do
    [[ " $created_network_args " == *" $expected_arg "* ]] || fail "uplink bridge must be created with ${expected_arg}"
done
created_network_args=""
ensure_owned_microcloud_network "mc-stud-ab12-up" "student01_microcloud" "ovn-uplink" "" >/dev/null
[[ " $created_network_args " == *" ipv4.address=none "* && " $created_network_args " != *"ipv4.nat"* ]] \
    || fail "an uplink without a subnet must stay IP-free"
created_network_args=""
ensure_owned_microcloud_network "mc-stud-ab12-ov" "student01_microcloud" "ovn-underlay" "172.28.9.0/24" >/dev/null
[[ " $created_network_args " == *" ipv4.address=none "* && " $created_network_args " != *"ipv4.nat"* ]] \
    || fail "dedicated underlay planes must stay IP-free"
mock_owner="demo_workspace"
mock_cidr=""

BATCH_WORKSPACE_NAMES=(batch01_microcloud batch02_microcloud batch03_microcloud)
MICROCLOUD_NODE_COUNT=3
allocate_batch_microcloud_cidrs
assert_equal "3" "${#BATCH_OVN_UNDERLAY_CIDRS[@]}" "batch OVN CIDR count"
assert_equal "3" "${#BATCH_CEPH_GENERAL_CIDRS[@]}" "batch Ceph CIDR count"
[[ "${BATCH_OVN_UNDERLAY_CIDRS[0]}" != "${BATCH_OVN_UNDERLAY_CIDRS[1]}" ]] \
    || fail "batch OVN CIDRs must be unique"
[[ "${BATCH_CEPH_GENERAL_CIDRS[0]}" != "${BATCH_CEPH_GENERAL_CIDRS[1]}" ]] \
    || fail "batch Ceph CIDRs must be unique"

mock_workspace_exists=true
mock_default_select_succeeds=true
mock_workspace_delete_succeeds=true
tofu() {
    if [[ "${1:-} ${2:-} ${3:-}" == "workspace select default" ]]; then
        [[ "$mock_default_select_succeeds" == true ]]
        return
    fi
    if [[ "${1:-} ${2:-}" == "workspace delete" ]]; then
        if [[ "$mock_workspace_delete_succeeds" == true ]]; then
            mock_workspace_exists=false
            return 0
        fi
        return 1
    fi
    if [[ "${1:-} ${2:-}" == "workspace list" ]]; then
        echo "default"
        if [[ "$mock_workspace_exists" == true ]]; then
            echo "demo_workspace"
        fi
        return 0
    fi
    fail "unexpected mocked tofu command: $*"
}

mock_default_select_succeeds=false
if delete_tofu_workspace "demo_workspace" >/dev/null; then
    fail "workspace cleanup must fail if selecting default fails"
fi
[[ "$mock_workspace_exists" == true ]] || fail "failed default selection must preserve the workspace"

mock_default_select_succeeds=true
mock_workspace_delete_succeeds=false
if delete_tofu_workspace "demo_workspace" >/dev/null; then
    fail "workspace cleanup must fail if workspace deletion fails"
fi
[[ "$mock_workspace_exists" == true ]] || fail "failed deletion must preserve the workspace"

mock_workspace_delete_succeeds=true
delete_tofu_workspace "demo_workspace" >/dev/null \
    || fail "an empty workspace should be deleted successfully"
[[ "$mock_workspace_exists" == false ]] || fail "successful cleanup must remove the workspace"

get_host_cpu_count() { echo 96; }
get_host_memory_mib() { echo 524288; }
get_existing_lxd_commitments() { echo "0 0"; }
get_batch_resource_request() { echo "36 288 442368 3240"; }
get_management_network_capacity() { echo 253; }
count_management_network_instances() { echo 0; }
get_storage_available_gib() { echo 2000; }
BATCH_LAB_COUNT=12
assert_equal "4" "$BATCH_CPU_OVERCOMMIT_LIMIT" "automatic CPU overcommit ceiling"
BATCH_RAM_OVERHEAD_PERCENT=15
print_batch_capacity_plan >/dev/null \
    || fail "the intended 12-lab 3:1 CPU and non-overcommitted RAM plan should pass"

get_batch_resource_request() { echo "36 385 442368 3240"; }
if print_batch_capacity_plan >/dev/null; then
    fail "a batch above the internal 4:1 CPU commit ceiling must fail"
fi

get_batch_resource_request() { echo "36 288 460000 3240"; }
if print_batch_capacity_plan >/dev/null; then
    fail "a batch above the physical RAM budget must fail"
fi

deploy_lab() {
    if [[ "$1" == "student02" ]]; then
        return 1
    fi
}

BATCH_LAB_COUNT=3
BATCH_USER_PREFIXES=(student01 student02 student03)
BATCH_WORKSPACE_NAMES=(student01_microcloud student02_microcloud student03_microcloud)
BATCH_INVENTORY_FILES=(inventory_student01_microcloud.yaml inventory_student02_microcloud.yaml inventory_student03_microcloud.yaml)
BATCH_OVN_UNDERLAY_CIDRS=()
BATCH_CEPH_GENERAL_CIDRS=()
if run_batch_deployments >/tmp/test-batch-summary.log 2>&1; then
    fail "a batch with any failed lab must exit non-zero"
fi
grep -q 'student01.*SUCCESS' /tmp/test-batch-summary.log \
    || fail "batch summary must report the first successful lab"
grep -q 'student02.*FAILED' /tmp/test-batch-summary.log \
    || fail "batch summary must report the failed lab"
grep -q 'student03.*SUCCESS' /tmp/test-batch-summary.log \
    || fail "batch must continue deploying remaining labs after a failure"
grep -q 'Batch completed with 1 failed lab(s): student02' /tmp/test-batch-summary.log \
    || fail "batch summary must list the failed lab name(s)"
rm -f /tmp/test-batch-summary.log

# --- Stage 1 A1: MicroCloud in-place node addition (full & training) ---
(
    LXD_STORAGE_POOL="default"
    lxc() {
        case "$*" in
            "config get team1-training-microcloud-node-1 limits.cpu") echo "4" ;;
            "config get team1-training-microcloud-node-1 limits.memory") echo "8GiB" ;;
            "profile device get team1-training-microcloud-iac-base root size") echo "40GiB" ;;
            "storage volume get default team1-training-microcloud-ceph-1 size") echo "150GiB" ;;
            "storage volume get default team1-training-microcloud-local-1 size") echo "25GiB" ;;
            "config device get team1-training-microcloud-node-1 eth2 network") echo "mc-team1-ovn" ;;
            *"user.lab-automation.cidr")
                if [[ "$*" == *"-ov "* ]]; then echo "10.241.10.0/24"; else echo "10.242.10.0/24"; fi
                ;;
            *) return 1 ;;
        esac
    }
    cfg="$(get_microcloud_config_from_state "team1_training-microcloud")"
    [[ "$cfg" == "4|8192|40|150|25|fully-segregated-4nic|10.241.10.0/24|10.242.10.0/24" ]] \
        || fail "get_microcloud_config_from_state must preserve CPU, RAM, disks and 4-NIC CIDRs (got: $cfg)"
)

# verify_microcloud_network_planes skips pre-OVN interface checks on existing nodes when start_node > 1.
(
    MICROCLOUD_NETWORK_MODE="standard-2nic"
    checked_nodes=()
    get_guest_interface_for_device() { echo "eth0"; }
    lxc() {
        if [[ "$1" == "exec" ]]; then
            checked_nodes+=("$2")
            case "$*" in
                *"ip -br link show"*) echo "eth1 UP" ;;
                *"ip -o addr show"*) return 0 ;;
                *"ip -4 route show default"*) echo "default via 10.0.0.1 dev eth0" ;;
            esac
            return 0
        fi
        return 0
    }
    verify_microcloud_network_planes "demo_microcloud" 4 4 >/dev/null
    [[ "${checked_nodes[*]}" == *"demo-microcloud-node-4"* && "${checked_nodes[*]}" != *"demo-microcloud-node-1"* ]] \
        || fail "Scale-out network plane check must validate only newly added nodes: ${checked_nodes[*]}"
)

# End-to-end Manage -> Add nodes in place for Training mode (prepares 4th VM only) and Full mode (runs Ansible),
# plus shrinking rejection.
(
    LXD_STORAGE_POOL="default"
    SSH_KEY_PATH="/tmp/fake_id_rsa_lab"
    list_existing_labs_for_scenario() { echo "alpha_training-microcloud"; }
    get_microcloud_node_count_from_state() { echo "3"; }
    get_microcloud_config_from_state() { echo "4|8192|40|100|20|standard-2nic||"; }
    check_service_resources() { return 0; }
    tb_write_access_cards() { echo "cards-updated" >> "$deploy_calls"; }
    lab_overview() { :; }
    deploy_calls="/tmp/test-mc-add-calls.log"
    : > "$deploy_calls"
    deploy_lab() {
        echo "mode=${DEPLOYMENT_MODE} ws=$2 count=${MICROCLOUD_NODE_COUNT} cpu=${MICROCLOUD_NODE_CPU} mem=${MICROCLOUD_NODE_MEMORY_MB} start=${MICROCLOUD_VERIFY_START_NODE}" >> "$deploy_calls"
    }

    # 1) Training mode: Manage (2) -> lab 1 -> Add nodes (1) -> default target (Enter => 4) + auto card refresh
    ( set -e; run_menu_action 5 <<< $'2\n1\n1\n' ) >/dev/null
    grep -qx 'mode=training ws=alpha_training-microcloud count=4 cpu=4 mem=8192 start=4' "$deploy_calls" \
        || fail "Training add-node must preserve sizing and expand to 4 nodes: $(cat "$deploy_calls")"
    grep -qx 'cards-updated' "$deploy_calls" \
        || fail "Training deployments must automatically refresh participant access cards"

    # 2) Full mode: Manage (2) -> lab 1 -> Add nodes (1) -> target 5
    list_existing_labs_for_scenario() { echo "alpha_microcloud"; }
    : > "$deploy_calls"
    ( set -e; run_menu_action 1 <<< $'2\n1\n1\n5\n' ) >/dev/null
    grep -qx 'mode=full ws=alpha_microcloud count=5 cpu=4 mem=8192 start=4' "$deploy_calls" \
        || fail "Full add-node must preserve sizing and expand to 5 nodes: $(cat "$deploy_calls")"

    # 3) Shrinking (3 -> 2) in add mode must be rejected with clear Rebuild hint.
    shrink_out="$( ( set -e; run_menu_action 1 <<< $'2\n1\n1\n2\n' ) 2>&1 || true )"
    [[ "$shrink_out" == *"Shrinking MicroCloud nodes in add mode is not supported. Choose rebuild to shrink."* ]] \
        || fail "Shrinking MicroCloud nodes in add mode must be rejected: $shrink_out"
    rm -f "$deploy_calls"
)

echo "All orchestrator network helper tests passed."
