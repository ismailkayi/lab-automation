#!/bin/bash
# Variables set here are read by the sourced orchestrator functions.
# shellcheck disable=SC2034
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
export LAB_OUTPUT_DIR="$TMP/output"
# shellcheck source=../orchestrate.sh
source "${REPO_ROOT}/orchestrate.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "Expected '$2' in '$1'"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "Did not expect '$2' in '$1'"; }
count_of() { grep -c -F -- "$2" <<< "$1" || true; }

# Replaces everything main() needs from the host. The OpenTofu mock prints the usual init noise.
mock_startup() {
    ensure_tools() { return 0; }
    detect_lxd_defaults() { LXD_NETWORK_NAME=mockbr0; LXD_STORAGE_POOL=default; }
    tofu() {
        case "${1:-} ${2:-}" in
            "init -input=false")
                echo "Initializing the backend..."
                echo "OpenTofu has been successfully initialized!"
                return "${TOFU_INIT_RC:-0}"
                ;;
            "workspace list") echo "  default" ;;
            *) fail "Unexpected OpenTofu call: $*" ;;
        esac
    }
}

# Runs main with the given input and stores its output and exit status. The status is captured without
# an || list because bash ignores errexit everywhere below one, which would hide errexit regressions.
run_main() {
    set +e
    output="$(main <<< "$1" 2>&1)"
    status=$?
    set -e
}

# Startup is quiet: no LXD summary and no OpenTofu output unless the init fails.
(
    mock_startup
    run_main "0"
    [[ "$status" == 0 ]] || fail "Exit must succeed, got $status"
    assert_contains "$output" "CANONICAL LAB DEPLOYMENT ENGINE"
    assert_contains "$output" "AUTOMATED DEPLOYMENTS (READY TO USE)"
    assert_contains "$output" "Exiting."
    for text in "Initializing" "OpenTofu has been" "LXD Environment" "Selected network" "Selected storage pool"; do
        assert_not_contains "$output" "$text"
    done
)
(
    mock_startup
    TOFU_INIT_RC=1
    run_main "0"
    [[ "$status" == 1 ]] || fail "A failed OpenTofu init must stop the script, got $status"
    assert_contains "$output" "Initializing the backend"
    assert_contains "$output" "OpenTofu initialization failed"
    assert_not_contains "$output" "AUTOMATED DEPLOYMENTS (READY TO USE)"
)
(
    mock_startup
    SCRIPT_DIR="$TMP/first-run"
    mkdir -p "$SCRIPT_DIR"
    run_main "0"
    assert_contains "$output" "first run only"
    mkdir -p "$SCRIPT_DIR/.terraform/providers"
    run_main "0"
    assert_not_contains "$output" "first run only"
)
(
    lxc() {
        case "${1:-} ${2:-}" in
            "info ") return 0 ;;
            "network list") echo "lxdbr0,YES,10.0.0.1/24" ;;
            "network show") echo "type: bridge" ;;
            "network get") echo "10.0.0.1/24" ;;
            "storage show") return 0 ;;
            *) fail "Unexpected LXD call: $*" ;;
        esac
    }
    output="$(detect_lxd_defaults 2>&1)"
    [[ -z "$output" ]] || fail "LXD defaults must be detected silently, got: $output"
    detect_lxd_defaults
    # shellcheck disable=SC2154 # exported by detect_lxd_defaults in orchestrate.sh
    [[ "$LXD_NETWORK_NAME $LXD_STORAGE_POOL $TF_VAR_lxd_network_name" == "lxdbr0 default lxdbr0" ]] ||
        fail "LXD defaults must still be selected and exported"
)

# The menu lists every option up to the last accepted number.
(
    menu="$(print_main_menu)"
    for number in $(seq 1 "$MAIN_MENU_LAST_OPTION"); do
        assert_contains "$menu" "${number}) "
    done
    assert_not_contains "$menu" "$((MAIN_MENU_LAST_OPTION + 1))) "
    assert_contains "$menu" "0) Exit"
)

# The groups follow the lab overview: participant labs, management, then one section for the instructor
# services. Cluster Manager is a service, so it must not sit under the infrastructure-only labs.
(
    menu="$(print_main_menu)"
    assert_not_contains "$menu" "INSTRUCTOR DEMOS"
    assert_not_contains "$menu" "Package & Snap Cache"
    previous=-1
    for heading in "AUTOMATED DEPLOYMENTS (READY TO USE)" "TRAINING LABS (INFRASTRUCTURE ONLY)" "SHARED & DEMO SERVICES" "ENVIRONMENT MANAGEMENT"; do
        assert_contains "$menu" "$heading"
        before="${menu%%"$heading"*}"
        (( ${#before} > previous )) || fail "$heading must follow the previous group"
        previous=${#before}
    done
    automated="${menu#*"AUTOMATED DEPLOYMENTS (READY TO USE)"}"
    automated="${automated%%"TRAINING LABS (INFRASTRUCTURE ONLY)"*}"
    for entry in "1) MicroCloud (automated deployment)" "2) MicroCloud 2-Site DR Demo" "3) Canonical K8s - Snap" "4) Canonical K8s - Juju"; do
        assert_contains "$automated" "$entry"
    done
    training="${menu#*"TRAINING LABS (INFRASTRUCTURE ONLY)"}"
    training="${training%%"SHARED & DEMO SERVICES"*}"
    for entry in "5) MicroCloud Training" "6) Canonical K8s - Snap Training" "7) Canonical K8s - Juju Training" "8) MicroCloud Classroom Bundle"; do
        assert_contains "$training" "$entry"
    done
    assert_not_contains "$training" "Cluster Manager"
    services="${menu#*"SHARED & DEMO SERVICES"}"
    services="${services%%"ENVIRONMENT MANAGEMENT"*}"
    for entry in "9) Cluster Manager (demo or training)" "10) Landscape" "11) COS Lite" "12) MAAS"; do
        assert_contains "$services" "$entry"
    done
    management="${menu#*"ENVIRONMENT MANAGEMENT"}"
    assert_contains "$management" "13) Manage Environments"
)

# The menu comes back after every action and 0 leaves it.
(
    mock_startup
    run_menu_action() { echo "ran action $1"; }
    run_main $'8\n9\n0'
    [[ "$status" == 0 ]] || fail "Leaving with 0 must succeed, got $status"
    assert_contains "$output" "ran action 8"
    assert_contains "$output" "ran action 9"
    [[ "$(count_of "$output" "AUTOMATED DEPLOYMENTS (READY TO USE)")" == 3 ]] || fail "The menu must be shown after each action"
    [[ "$(count_of "$output" "CANONICAL LAB DEPLOYMENT ENGINE")" == 3 ]] || fail "The banner must head each menu"
)

# Empty and invalid input ask again without repeating the menu; spaces and a leading zero are accepted.
(
    mock_startup
    run_menu_action() { echo "ran action $1"; }
    run_main $'\nabc\n'"$((MAIN_MENU_LAST_OPTION + 1))"$'\n99\n-1\n1 2\n  8  \n08\n0'
    [[ "$status" == 0 ]] || fail "Exit must succeed, got $status"
    [[ "$(count_of "$output" "Invalid selection. Enter a number from 0 to ${MAIN_MENU_LAST_OPTION}.")" == 5 ]] ||
        fail "Five invalid entries expected: $output"
    [[ "$(count_of "$output" "ran action 8")" == 2 ]] || fail "'  8  ' and '08' must run option 8"
    [[ "$(count_of "$output" "AUTOMATED DEPLOYMENTS (READY TO USE)")" == 3 ]] || fail "Invalid input must not repeat the menu"
)

# A failing action is reported and does not end the session; the last status survives the end of input.
(
    mock_startup
    run_menu_action() { echo "ran action $1"; [[ "$1" != 4 ]] || exit 3; }
    run_main $'4\n8\n0'
    [[ "$status" == 0 ]] || fail "A later successful exit must win, got $status"
    assert_contains "$output" "The action ended with exit status 3"
    assert_contains "$output" "ran action 8"
    run_main $'8\n4'
    [[ "$status" == 3 ]] || fail "End of input after a failed action must keep its status, got $status"
    run_main $'4\n8'
    [[ "$status" == 0 ]] || fail "End of input after a successful action must succeed, got $status"
)

# errexit stays active inside an action and state does not leak into the next one.
(
    mock_startup
    run_menu_action() { false; echo "NOT REACHED"; }
    run_main $'8\n0'
    assert_not_contains "$output" "NOT REACHED"
    assert_contains "$output" "The action ended with exit status 1"
)
(
    mock_startup
    run_menu_action() { echo "seen=${SEEN:-none}"; SEEN=yes; }
    run_main $'8\n8\n0'
    [[ "$(count_of "$output" "seen=none")" == 2 ]] || fail "Actions must not share variables: $output"
)

# Piped input is never consumed by the pause, so scripted runs need no extra lines.
(
    { pause_before_menu > "$TMP/pause-output" 2>&1; read -r next_line; } <<< "left for the menu"
    [[ "$next_line" == "left for the menu" ]] || fail "The pause must not read piped input, got '$next_line'"
    assert_not_contains "$(< "$TMP/pause-output")" "Press Enter"
)

# In an interactive terminal the output of every action stays on screen until Enter is pressed;
# only then is the screen cleared and the menu shown.
(
    mock_startup
    stdin_is_tty() { return 0; }
    discard_pending_input() { :; }
    clear_screen() { echo "[screen cleared]"; }
    run_menu_action() { echo "ran action $1"; [[ "$1" != 4 ]] || exit 3; }
    run_main $'8\n\n4\n\n0'
    [[ "$status" == 0 ]] || fail "Leaving with 0 must succeed, got $status"
    [[ "$(count_of "$output" "Press Enter to return to the main menu")" == 2 ]] ||
        fail "Each action must wait for Enter, and 0 must not: $output"
    [[ "$(count_of "$output" "[screen cleared]")" == 3 ]] ||
        fail "The screen must be cleared at startup and after each Enter: $output"
    [[ "$(count_of "$output" "AUTOMATED DEPLOYMENTS (READY TO USE)")" == 3 ]] || fail "The menu must be shown after each Enter"
    before_pause="${output%%Press Enter*}"
    assert_contains "$before_pause" "ran action 8"
    [[ "$(count_of "$before_pause" "AUTOMATED DEPLOYMENTS (READY TO USE)")" == 1 ]] ||
        fail "The menu must not appear before Enter is pressed: $before_pause"
    after_pause="${output#*Press Enter to return to the main menu...}"
    [[ "$after_pause" == *"[screen cleared]"*"CANONICAL LAB DEPLOYMENT ENGINE"*"AUTOMATED DEPLOYMENTS (READY TO USE)"* ]] ||
        fail "The screen must be cleared before the menu: $after_pause"
    failed_run="${output#*ran action 4}"
    [[ "$failed_run" == *"The action ended with exit status 3"*"Press Enter"* ]] ||
        fail "A failure must be reported before the pause: $failed_run"
)
(
    mock_startup
    stdin_is_tty() { return 0; }
    discard_pending_input() { :; }
    clear_screen() { :; }
    run_menu_action() { exit 3; }
    run_main $'4'
    [[ "$status" == 3 ]] || fail "End of input at the pause must keep the last status, got $status"
    assert_contains "$output" "Press Enter to return to the main menu"
    [[ "$(count_of "$output" "AUTOMATED DEPLOYMENTS (READY TO USE)")" == 1 ]] || fail "No menu may follow the end of input"
)

# Every main menu number reaches its function, and Environment Management (13) routes all 7 sub-actions.
(
    mock_startup
    dr_demo_menu() { echo "called dr_demo_menu"; }
    training_bundle_install() { echo "called training_bundle_install"; }
    cluster_manager_menu() { echo "called cluster_manager_menu"; }
    landscape_install() { echo "called landscape_install"; }
    cos_install() { echo "called cos_install"; }
    maas_install() { echo "called maas_install"; }
    environment_management_menu() { echo "called environment_management_menu"; }
    run_main $'2\n8\n9\n10\n11\n12\n13\n0'
    previous=-1
    for name in dr_demo_menu training_bundle_install cluster_manager_menu landscape_install cos_install maas_install environment_management_menu; do
        assert_contains "$output" "called ${name}"
        before="${output%%"called ${name}"*}"
        (( ${#before} > previous )) || fail "$name must run in menu order"
        previous=${#before}
    done
    status=0
    output="$(run_menu_action 14 2>&1)" || status=$?
    [[ "$status" == 1 ]] || fail "An unknown action must fail, got $status"
    assert_contains "$output" "Invalid selection."
)
# Verify all 8 sub-actions inside the real environment_management_menu.
(
    lab_overview() { echo "sub_overview"; }
    lab_student_progress() { echo "sub_progress"; }
    power_management_menu() { echo "sub_power"; }
    reset_all_demos() { echo "sub_reset"; }
    tb_write_access_cards() { echo "sub_cards"; }
    run_preflight() { echo "sub_preflight"; }
    destroy_menu() { echo "sub_destroy"; }
    tunnel_users_menu() { echo "sub_tunnel_users"; }
    TRAINING_CARDS_DIR="$TMP/cards"
    env_out="$(environment_management_menu <<< $'1\n2\n3\n4\n5\n6\n8\n7\n0' 2>&1)" || fail "environment_management_menu failed"
    for heading in "▸ Status & Visibility" "▸ Power & Demo Lifecycle" "▸ Classroom & Host Readiness" "▸ Teardown"; do
        assert_contains "$env_out" "$heading"
    done
    for sub in sub_overview sub_progress sub_power sub_reset sub_cards sub_preflight sub_tunnel_users sub_destroy; do
        assert_contains "$env_out" "$sub"
    done
)

# Cancelling inside a lab flow returns to the main menu instead of ending the script.
(
    mock_startup
    run_main $'5\n0\n0'
    [[ "$status" == 0 ]] || fail "Cancelling a lab flow must not fail, got $status"
    assert_contains "$output" "Existing Training Labs"
    assert_contains "$output" "Cancelled."
    [[ "$(count_of "$output" "AUTOMATED DEPLOYMENTS (READY TO USE)")" == 2 ]] || fail "The main menu must come back after Cancel"
    assert_contains "$output" "Exiting."
)

# Destroy lists the environments again after each removal, with fresh numbers.
destroy_fixture() {
    : > "$TMP/calls"
    touch "$TMP/cos-installed" "$TMP/maas-installed"
    cm_installed() { return 1; }
    landscape_instances() { :; }
    LANDSCAPE_SETTINGS="$TMP/missing-landscape.env"
    PKG_CACHE_SETTINGS="$TMP/missing-pkg-cache.env"
    TUNNEL_USERS_STATE_DIR="$TMP/missing-tunnel-users"
    TUNNEL_USERS_REGISTRY="$TUNNEL_USERS_STATE_DIR/managed-users.txt"
    tunnel_users_list() { return 0; }
    tofu() {
        [[ "$*" == "workspace list" ]] || fail "Unexpected OpenTofu call: $*"
        cat "$TMP/workspaces"
    }
    printf '  default\n' > "$TMP/workspaces"
    cos_installed() { [[ -f "$TMP/cos-installed" ]]; }
    maas_installed() { [[ -f "$TMP/maas-installed" ]]; }
    cos_destroy() { rm -f "$TMP/cos-installed"; echo "cos destroyed" >> "$TMP/calls"; }
    maas_destroy() { rm -f "$TMP/maas-installed"; echo "maas destroyed" >> "$TMP/calls"; }
}
(
    destroy_fixture
    output="$(destroy_menu <<< $'1\nyes\n1\nyes' 2>&1)" || fail "Destroying every environment must succeed"
    [[ "$(cat "$TMP/calls")" == $'cos destroyed\nmaas destroyed' ]] ||
        fail "Both demos must be destroyed once each: $(cat "$TMP/calls")"
    assert_contains "$output" "0) Back to the main menu"
    assert_contains "$output" "No active lab environments"
    [[ "$(count_of "$output" "ACTIVE ENVIRONMENTS")" == 2 ]] || fail "The list must be shown again after a destroy"
)
(
    destroy_fixture
    rm -f "$TMP/maas-installed"
    output="$(destroy_menu <<< $'5\n1\nno\n0' 2>&1)" || fail "Backing out must succeed"
    assert_contains "$output" "Invalid selection."
    assert_contains "$output" "Cancelled."
    [[ ! -s "$TMP/calls" ]] || fail "Nothing may be destroyed without 'yes'"
    [[ "$(count_of "$output" "ACTIVE ENVIRONMENTS")" == 3 ]] || fail "Invalid and declined entries must list again"
)
(
    destroy_fixture
    rm -f "$TMP/maas-installed"
    status=0
    destroy_menu < /dev/null > "$TMP/eof-output" 2>&1 || status=$?
    [[ "$status" == 0 ]] || fail "End of input must leave the destroy menu, got $status"
    cos_destroy() { return 1; }
    status=0
    destroy_menu <<< $'1\nyes' > /dev/null 2>&1 || status=$?
    [[ "$status" == 1 ]] || fail "A failed destroy must be reported, got $status"
)
(
    destroy_fixture
    rm -f "$TMP/cos-installed" "$TMP/maas-installed"
    printf '  default\n  group1_training-microcloud\n' > "$TMP/workspaces"
    get_microcloud_node_count_from_state() { echo 4; }
    destroy_environment() {
        echo "destroyed $1 $2 $3 $6 $7" >> "$TMP/calls"
        printf '  default\n' > "$TMP/workspaces"
    }
    output="$(destroy_menu <<< $'1\nyes' 2>&1)" || fail "Destroying a lab must succeed"
    [[ "$(cat "$TMP/calls")" == "destroyed group1_training-microcloud group1 microcloud training 4" ]] ||
        fail "The lab must be destroyed with its metadata: $(cat "$TMP/calls")"
    assert_contains "$output" "successfully destroyed"
    assert_contains "$output" "No active lab environments"
)
# Prefix destroy ('p') removes only matching workspaces and their access cards; 'a' destroys everything.
(
    destroy_fixture
    TRAINING_ACCESS_DIR="$TMP/lab-automation/training-access"
    TRAINING_CARDS_DIR="$TRAINING_ACCESS_DIR/cards"
    mkdir -p "$TRAINING_CARDS_DIR"
    touch "$TRAINING_CARDS_DIR/student01.txt" "$TRAINING_CARDS_DIR/student02.txt" "$TRAINING_CARDS_DIR/other.txt" \
        "$TRAINING_ACCESS_DIR/instructor-summary.txt"
    printf '  default\n  student01_training-microcloud\n  student02_training-microcloud\n  other_training-microcloud\n' > "$TMP/workspaces"
    get_microcloud_node_count_from_state() { echo 3; }
    destroy_environment() {
        echo "destroyed $1" >> "$TMP/calls"
        grep -vx "  $1" "$TMP/workspaces" > "$TMP/workspaces.next"
        mv "$TMP/workspaces.next" "$TMP/workspaces"
    }
    output="$(destroy_menu <<< $'p\nnope\np\nstudent\nyes\n0' 2>&1)" || fail "Prefix destroy must succeed"
    assert_contains "$output" "No active lab environments match prefix 'nope'."
    assert_contains "$output" "Matched 2 lab environment(s) for prefix 'student':"
    [[ "$(cat "$TMP/calls")" == $'destroyed student01_training-microcloud\ndestroyed student02_training-microcloud' ]] ||
        fail "Only matching prefix workspaces may be destroyed: $(cat "$TMP/calls")"
    [[ ! -e "$TRAINING_CARDS_DIR/student01.txt" && ! -e "$TRAINING_CARDS_DIR/student02.txt" ]] ||
        fail "Access cards for destroyed training labs must be removed"
    [[ -e "$TRAINING_CARDS_DIR/other.txt" && -e "$TMP/cos-installed" ]] ||
        fail "Unmatched labs and shared services must remain intact"

    # Now destroy ALL ('a') removes remaining workspaces, services and training-access dir.
    : > "$TMP/calls"
    output="$(destroy_menu <<< $'a\nyes' 2>&1)" || fail "Destroy ALL must succeed"
    assert_contains "$output" "All active environments and saved training access cards removed."
    [[ "$(cat "$TMP/calls")" == $'destroyed other_training-microcloud\nmaas destroyed\ncos destroyed' ]] ||
        fail "Destroy ALL must remove remaining labs and all active services: $(cat "$TMP/calls")"
    [[ ! -d "$TRAINING_ACCESS_DIR" ]] || fail "Destroy ALL must remove training-access directory"
)
# detach_ubuntu_pro_from_workspace detaches running attached nodes, skips stopped/unattached, and warns on failure.
(
    lxc() {
        if [[ "$1" == "list" ]]; then
            printf 'student01-training-microcloud-node-1,RUNNING\nstudent01-training-microcloud-node-2,STOPPED\nstudent01-training-microcloud-node-3,RUNNING\nstudent01-training-microcloud-node-4,RUNNING\n'
            return 0
        fi
        if [[ "$1" == "exec" ]]; then
            case "$2" in
                *node-1) echo "detached" ;;
                *node-3) echo "not attached" ;;
                *node-4) echo "detach-failed"; return 1 ;;
            esac
            return 0
        fi
        fail "Unexpected lxc call: $*"
    }
    output="$(detach_ubuntu_pro_from_workspace "student01_training-microcloud" 2>&1)" ||
        fail "detach_ubuntu_pro_from_workspace must be best-effort and not abort destroy"
    assert_contains "$output" "Ubuntu Pro detached from student01-training-microcloud-node-1."
    assert_contains "$output" "Could not detach Ubuntu Pro from student01-training-microcloud-node-4"
    [[ "$output" != *"node-2"* && "$output" != *"node-3"* ]] ||
        fail "Stopped and unattached nodes must stay quiet: $output"
)

echo "PASS: quiet startup, menu loop, interactive pause, input handling, failure status, action isolation, menu wiring and destroy loop"
