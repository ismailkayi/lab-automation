#!/bin/bash
# Tests for Cluster Manager demo profile + auto-enrollment, 2-Site MicroCloud DR Demo,
# combined DR + Cluster Manager Demo, and non-destructive Demo Reset (menu 16 / --reset-demos).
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

# 1. Cluster Manager demo profile (0 student accounts), Lab overview rendering, and auto-enrollment.
(
    CM_STATE_DIR="$TMP/cm-demo"
    CM_SETTINGS="$CM_STATE_DIR/settings.env"
    cm_pick_subnet_prefix() { echo "172.31.22"; }

    CM_PROFILE=demo cm_prepare_settings
    [[ "$(stat -c %a "$CM_SETTINGS")" == "600" ]] || fail "CM demo settings must be 600"
    grep -qx 'PROFILE=demo' "$CM_SETTINGS" || fail "PROFILE=demo must be saved"
    grep -qx 'PARTICIPANT_COUNT=0' "$CM_SETTINGS" || fail "Demo profile must create 0 student accounts"
    cm_write_access_files
    [[ "$(wc -l < "$CM_STATE_DIR/participant-access.csv")" == "1" ]] ||
        fail "Demo CSV must contain only the header line"
    assert_contains "$(cat "$CM_STATE_DIR/instructor-access.txt")" "Profile:          demo"

    # Lab overview shows "demo profile (instructor only)" when PARTICIPANT_COUNT=0 (including under strict set -e).
    lxc() {
        [[ "$*" == "list --format json" ]] && { echo "[]"; return 0; }
        echo "RUNNING"
    }
    tofu() { echo "  default"; }
    landscape_status() { :; }
    cos_lxc() { :; }
    maas_lxc() { :; }
    LAB_OVERVIEW_DIR="$TMP/cm-demo-ov"
    COS_ACCESS="$TMP/missing-cos"
    MAAS_ACCESS="$TMP/missing-maas"
    set +e
    ov_out="$(set -e; lab_overview)"
    ov_rc=$?
    set -e
    [[ "$ov_rc" == "0" ]] || fail "lab_overview under set -e failed with demo Cluster Manager (rc=$ov_rc)"
    assert_contains "$ov_out" "https://172.31.22.220"
    assert_contains "$ov_out" "demo profile (instructor only)"

    # cm_enroll_microcloud_workspace parses Juju enroll-cluster JSON and calls microcloud cluster-manager join.
    : > "$TMP/cm-calls"
    rm -f "$TMP/enrolled"
    cm_lxc() {
        echo "cm_lxc $*" >> "$TMP/cm-calls"
        printf '{"microcloud-cluster-manager-k8s/0":{"results":{"token":"JoinTokenBase64XYZ1234567890"}}}\n'
    }
    lxc() {
        echo "lxc $*" >> "$TMP/cm-calls"
        if [[ "$1" == "info" ]]; then return 0; fi
        if [[ "$*" == *"cluster-manager show"* ]]; then
            [[ -f "$TMP/enrolled" ]] && echo "address: https://172.31.22.220:9100" || echo ""
            return 0
        fi
        if [[ "$*" == *"cluster-manager join"* ]]; then
            touch "$TMP/enrolled"
            return 0
        fi
        return 0
    }
    cm_enroll_microcloud_workspace "sitea_microcloud" "sitea" >/dev/null
    assert_contains "$(cat "$TMP/cm-calls")" "microcloud cluster-manager join JoinTokenBase64XYZ1234567890"

    # Re-running enrollment is idempotent (skips token generation when already joined).
    : > "$TMP/cm-calls"
    cm_enroll_microcloud_workspace "sitea_microcloud" "sitea" >/dev/null
    assert_not_contains "$(cat "$TMP/cm-calls")" "enroll-cluster"
)

# 2. Combined 2-Site DR + Cluster Manager Demo reserves CM budget, deploys sitea+siteb, wires DR, and enrolls both.
(
    DR_DEMO_STATE_DIR="$TMP/dr-state"
    DR_DEMO_GUIDE="$DR_DEMO_STATE_DIR/walkthrough.txt"
    CM_SETTINGS="$TMP/cm-combined.env"
    printf 'SUBNET_PREFIX=172.31.9\n' > "$CM_SETTINGS"
    : > "$TMP/dr-calls"

    cm_lxc() { return 1; }
    workspace_exists() { return 1; }
    configure_microcloud_sizing() {
        echo "sizing $1 reserved=${BATCH_RESERVED_CPU}/${BATCH_RESERVED_MEMORY_MIB}" >> "$TMP/dr-calls"
    }
    validate_batch_resource_names() { :; }
    validate_batch_existing_workspaces() { :; }
    print_batch_capacity_plan() { echo "plan" >> "$TMP/dr-calls"; }
    cm_install() { echo "cm_install profile=${CM_PROFILE}" >> "$TMP/dr-calls"; }
    run_batch_deployments() { echo "batch ${BATCH_WORKSPACE_NAMES[*]}" >> "$TMP/dr-calls"; }
    dr_demo_configure_replication() { echo "configure_replication" >> "$TMP/dr-calls"; }
    cm_enroll_microcloud_workspace() { echo "enroll $1 as $2" >> "$TMP/dr-calls"; }
    get_node_primary_ip() { echo "10.50.0.10"; }

    dr_demo_install 1 <<< "y" >/dev/null
    calls="$(cat "$TMP/dr-calls")"
    assert_contains "$calls" "sizing 3 reserved=6/12288"
    assert_contains "$calls" $'cm_install profile=demo\nbatch sitea_microcloud siteb_microcloud\nconfigure_replication\nenroll sitea_microcloud as sitea\nenroll siteb_microcloud as siteb'
    [[ -f "$DR_DEMO_GUIDE" && "$(stat -c %a "$DR_DEMO_GUIDE")" == "600" ]] ||
        fail "Walkthrough guide must be written with 0600 permissions"
    assert_contains "$(cat "$DR_DEMO_GUIDE")" "Planned zero-data-loss switchover"
    assert_contains "$(cat "$DR_DEMO_GUIDE")" "dr-vm"
)

# 3. Demo Reset restores MAAS/COS/Landscape demos and fails back Site B -> Site A, while ignoring Training profiles.
(
    : > "$TMP/reset-calls"
    maas_installed() { return 0; }
    maas_saved_profile() { echo "demo"; }
    maas_lxc() {
        echo "maas_lxc $*" >> "$TMP/reset-calls"
        [[ "$1" == "list" ]] && echo "RUNNING"
        return 0
    }
    cos_installed() { return 0; }
    cos_saved_profile() { echo "demo"; }
    cos_lxc() {
        echo "cos_lxc $*" >> "$TMP/reset-calls"
        [[ "$1" == "list" ]] && echo "RUNNING"
        return 0
    }
    landscape_saved_profile() { echo "training"; }
    landscape_instances() { echo "lab-landscape"; }
    landscape_lxc() { fail "Training Landscape must not be touched by Demo Reset!"; }

    # Simulate DR demo after a failover where siteb's dr-demo project became 'leader'.
    dr_demo_installed() { return 0; }
    dr_demo_ensure_site_running() { echo "ensure_running $1" >> "$TMP/reset-calls"; }
    dr_demo_exec() {
        local node="$1"
        shift
        echo "dr_exec ${node} $*" >> "$TMP/reset-calls"
        if [[ "$node" == "siteb-microcloud-node-1" && "$*" == *"project show dr-demo"* ]]; then
            echo "replica_mode: leader"
            return 0
        fi
        if [[ "$*" == *"remote list"* ]]; then
            return 0
        fi
        if [[ "$*" == *"cluster link list"* ]]; then
            return 0
        fi
        return 0
    }

    reset_all_demos >/dev/null
    rcalls="$(cat "$TMP/reset-calls")"
    assert_contains "$rcalls" "maas_lxc exec local:lab-maas"
    assert_contains "$rcalls" "cos_lxc delete --force local:cos-demo-workload"
    assert_contains "$rcalls" "lxc replicator run to-site-b --restore --project dr-demo"
    assert_contains "$rcalls" "dr_exec siteb-microcloud-node-1 lxc project demote-replica dr-demo"
    assert_contains "$rcalls" "dr_exec sitea-microcloud-node-1 lxc project promote-replica dr-demo"
)

# 4. Fresh & steady-state DR replication: no --accept-certificate with trust tokens, and idempotent replica.mode.
(
    : > "$TMP/fresh-calls"
    dr_demo_ensure_site_running() { :; }
    dr_demo_exec() {
        local node="$1"
        shift
        echo "dr_exec ${node} $*" >> "$TMP/fresh-calls"
        if [[ "$*" == *"remote list"* || "$*" == *"cluster link list"* ]]; then
            return 1
        fi
        if [[ "$*" == *"config trust add"* || "$*" == *"cluster link create site-b"* ]]; then
            echo "TokenLine123"
            return 0
        fi
        if [[ "$node" == "sitea-microcloud-node-1" && "$*" == *"project show dr-demo"* ]]; then
            echo "replica_mode: leader"
            return 0
        fi
        if [[ "$node" == "siteb-microcloud-node-1" && "$*" == *"project show dr-demo"* ]]; then
            echo "replica_mode: standby"
            return 0
        fi
        return 0
    }
    dr_demo_configure_replication >/dev/null
    fcalls="$(cat "$TMP/fresh-calls")"
    assert_contains "$fcalls" "dr_exec sitea-microcloud-node-1 lxc remote add site-b TokenLine123"
    assert_contains "$fcalls" "dr_exec siteb-microcloud-node-1 lxc remote add site-a TokenLine123"
    assert_not_contains "$fcalls" "--accept-certificate"
    assert_not_contains "$fcalls" "demote-replica"
    assert_not_contains "$fcalls" "promote-replica"
)

# 5. Ansible failure inside `run_batch_deployments || ...` must propagate and never print Deployed Successfully,
# and playbooks/microcloud.yml must never pass the invalid `-c` flag to `lxc cluster list`.
(
    if grep -Eq 'lxc cluster list[^#]* -c( |$)' "${REPO_ROOT}/playbooks/microcloud.yml"; then
        fail "playbooks/microcloud.yml must not pass -c to lxc cluster list"
    fi

    scenario="microcloud"
    DEPLOYMENT_MODE="full"
    DEPLOYMENT_SCOPE="batch"
    BATCH_LAB_COUNT=1
    BATCH_USER_PREFIXES=("broken")
    BATCH_WORKSPACE_NAMES=("broken_microcloud")
    BATCH_INVENTORY_FILES=("inventory_broken_microcloud.yaml")
    BATCH_OVN_UNDERLAY_CIDRS=()
    BATCH_CEPH_GENERAL_CIDRS=()

    tofu() { return 0; }
    reconcile_microcloud_orphans_with_state() { return 0; }
    resolve_microcloud_uplink_network_name() { echo "broken-uplink"; }
    resolve_microcloud_plane_network_name() { echo "broken-$2"; }
    resolve_microcloud_uplink_cidr() { echo "172.30.99.0/24"; }
    ensure_owned_microcloud_network() { return 0; }
    verify_microcloud_network_planes() { return 0; }
    pkg_cache_configure_workspace_vms() { return 0; }
    pkg_cache_stage_snaps_to_lab() { return 0; }
    ansible-playbook() { return 2; }

    wrapper() {
        run_batch_deployments || return 1
    }
    rc=0
    out="$(wrapper 2>&1)" || rc=$?
    [[ "$rc" == "1" ]] || fail "Batch wrapper must return 1 when ansible-playbook fails, got $rc"
    assert_not_contains "$out" "MicroCloud Lab Deployed Successfully!"
    assert_contains "$out" "FAILED"
)

echo "PASS: Cluster Manager demo & auto-enrollment, 2-Site DR demo, combined DR+CM demo, and Demo Reset"
