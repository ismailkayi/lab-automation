#!/bin/bash
# Variables set here are read by the sourced overview functions.
# shellcheck disable=SC2034
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset SSH_CONNECTION SSH_CLIENT LAB_REMOTE_ACTIVE TB_HOST_ADDRESS
# shellcheck source=../orchestrate.sh
source "${REPO_ROOT}/orchestrate.sh"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "Expected '$2' in '$1'"; }

LAB_OVERVIEW_DIR="$TMP/overview"
TRAINING_CARDS_DIR="$TMP/no-cards"
CM_STATE_DIR="$TMP/cm"
LANDSCAPE_SETTINGS="$TMP/landscape.env"
COS_SETTINGS="$TMP/cos-settings.env"
COS_ACCESS="$TMP/cos.env"
MAAS_SETTINGS="$TMP/maas-settings.env"
MAAS_ACCESS="$TMP/maas.env"
mkdir -p "$CM_STATE_DIR"

lxc() {
    case "$*" in
        "list --format json") cat "$TMP/nodes.json" ;;
        "--project default list local:lab-cluster-manager --format csv -c s")
            echo RUNNING ;;
        *) fail "Unexpected LXD call: $*" ;;
    esac
}
tofu() {
    [[ "$*" == "workspace list" ]] || fail "Unexpected OpenTofu call: $*"
    printf '  default\n  group10_training-microcloud\n  snap_k8s-snap\n'
    printf '* group2_training-microcloud\n  juju_training-k8s-juju\n'
    printf '  group1_training-microcloud\n  unsupported_workspace\n'
}
cos_lxc() { echo RUNNING; }
maas_lxc() { echo RUNNING; }
landscape_status() { echo RUNNING; }
landscape_ip() { echo 10.1.1.2; }
landscape_instances() { printf 'lab-landscape\nlab-landscape-client-2404\n'; }
get_microcloud_uplink_cidr() {
    case "$1" in
        group1_*) echo 172.30.1.0/24 ;;
        group2_*) echo 172.30.2.0/24 ;;
        group10_*) echo "" ;;
        *) fail "Uplink lookup for a non-MicroCloud lab: $1" ;;
    esac
}

cat > "$CM_STATE_DIR/participant-access.csv" <<'EOF'
username,password,cm_url,keycloak_url
group1,test1,https://172.31.0.220,http://172.31.0.210:8080
group2,test2,https://172.31.0.220,http://172.31.0.210:8080
EOF
cat > "$CM_STATE_DIR/settings.env" <<'EOF'
SUBNET_PREFIX=172.31.0
PARTICIPANT_PREFIX=group
PARTICIPANT_COUNT=2
INSTRUCTOR_PASSWORD=InstructorTest123
KEYCLOAK_ADMIN_PASSWORD=KeycloakTest123
OIDC_CLIENT_SECRET=OidcSecretMustStayHidden
EOF
cat > "$LANDSCAPE_SETTINGS" <<'EOF'
ADMIN_EMAIL=instructor@example.test
ADMIN_PASSWORD=LandscapeTest123
EOF
cat > "$COS_ACCESS" <<'EOF'
COS_IP=172.31.7.200
GRAFANA_PASSWORD=GrafanaTest123
DASHBOARD_PATH=/cos-grafana/d/lxd/lxd
EOF
cat > "$MAAS_SETTINGS" <<'EOF'
ADMIN_PASSWORD=MaasTest123
EOF
cat > "$MAAS_ACCESS" <<'EOF'
MAAS_IP=172.31.9.5
MAAS_VERSION=3.8.0
EOF
cat > "$TMP/nodes.json" <<'EOF'
[
  {"name": "group1-training-microcloud-node-10", "status": "STOPPED", "state": null},
  {"name": "group1-training-microcloud-node-2", "status": "RUNNING",
   "state": {"network": {
     "enp6s0": {"addresses": [{"family": "inet", "scope": "global", "address": "172.30.1.2"}]},
     "enp5s0": {"addresses": [{"family": "inet", "scope": "global", "address": "10.0.0.2"}]}
   }}},
  {"name": "group2-training-microcloud-node-1", "status": "Running",
   "state": {"network": {
     "eth0": {"addresses": [
       {"family": "inet6", "scope": "global", "address": "2001:db8::3"},
       {"family": "inet", "scope": "global", "address": "10.0.0.3"}
     ]}
   }}},
  {"name": "snap-k8s-snap-cp-1", "status": "Running",
   "state": {"network": {"enp5s0": {"addresses": [
     {"family": "inet", "scope": "global", "address": "10.0.0.4"}
   ]}}}},
  {"name": "lab-unrelated", "status": "RUNNING", "state": null}
]
EOF

lab_overview > "$TMP/output"
output="$(cat "$TMP/output")"
for text in "Instructor services" "Participant labs (5)" "Export" \
    "┌─ group1  [MicroCloud training · 1/2 Running]" \
    "┌─ group10  [MicroCloud training · no VMs]" \
    "┌─ snap  [K8s Snap · 1/1 Running]" \
    "┌─ juju  [K8s Juju training · no VMs]" "no nodes found" \
    "▸ OVN uplink (microcloud init)" "▸ Network forwards (after init)" \
    "DR partner         instructor" "UPLINK ipv4.routes 172.30.1.224/27" \
    "https://172.31.0.220" "Username           instructor" \
    "Password           InstructorTest123" \
    "Keycloak           http://172.31.0.210:8080/admin/" \
    "Keycloak user      lab-admin" "Keycloak password  KeycloakTest123" \
    "Accounts           2 participant accounts" "Participant logins menu 9 > Show access" \
    "https://10.1.1.2/" "Password           LandscapeTest123" \
    "http://172.31.7.200/cos-grafana" "Password           GrafanaTest123" \
    "http://172.31.9.5:5240/MAAS" "Password           MaasTest123"; do
    assert_contains "$output" "$text"
done
[[ "$output" != *"OidcSecretMustStayHidden"* ]] || fail "The overview must not print the OIDC client secret"

# TTY rendering enables ANSI color accents while preserving literal content.
tty_output="$(LAB_FORCE_COLOR=1 lab_overview)"
[[ "$tty_output" == *$'\033['* ]] || fail "Interactive TTY overview should include ANSI styling"

python3 - "$TMP/output" "$LAB_OVERVIEW_DIR/all-labs.csv" <<'PY'
import csv
import pathlib
import re
import sys

text = pathlib.Path(sys.argv[1]).read_text()
assert "\x1b" not in text, "Redirected overview must be plain text"
assert text.index("Instructor services") < text.index("Participant labs (5)") < text.index("══ Export ")
assert text.index("┌─ group1 ") < text.index("┌─ group2 ") < text.index("┌─ group10 "), "Natural lab order"
assert text.index("node-2") < text.index("node-10"), "Natural node order"
assert re.search(r"NODE\s+STATE\s+MANAGEMENT IP", text)
assert re.search(r"node-2\s+RUNNING\s+10\.0\.0\.2", text), "Prefer management NIC"
assert re.search(r"node-10\s+STOPPED\s+-", text), "Keep nodes with no address"
assert "lab-unrelated" not in text
for line in text.splitlines():
    if "CSV (all labs)" not in line:  # The user's state-directory path may be long.
        assert len(line) <= 80, f"Unexpectedly wide overview line: {line!r}"

csv_path = pathlib.Path(sys.argv[2])
with csv_path.open() as stream:
    rows = list(csv.reader(stream))
assert rows == [
    ["type", "lab", "dr_partner", "node_ips", "uplink_gateway", "uplink_first",
     "uplink_last", "uplink_dns", "forward_routes"],
    ["MicroCloud training", "group1", "group2", "10.0.0.2 -", "172.30.1.1/24",
     "172.30.1.100", "172.30.1.200", "8.8.8.8", "172.30.1.224/27"],
    ["MicroCloud training", "group2", "group1", "10.0.0.3", "172.30.2.1/24",
     "172.30.2.100", "172.30.2.200", "8.8.8.8", "172.30.2.224/27"],
    ["MicroCloud training", "group10", "instructor", "", "", "", "", "", ""],
    ["K8s Juju training", "juju", "", "", "", "", "", "", ""],
    ["K8s Snap", "snap", "", "10.0.0.4", "", "", "", "", ""],
], "CSV schema, values, ordering and DR pairing must remain unchanged"
assert csv_path.stat().st_mode & 0o777 == 0o600
assert csv_path.parent.stat().st_mode & 0o777 == 0o700
PY

# A fully deployed MicroCloud is shown too, but never enters training DR pairs.
(
    lab_overview_list_labs() { echo "full full_microcloud microcloud full"; }
    lab_overview_nodes() { echo "node-1|RUNNING|10.0.0.5"; }
    get_microcloud_uplink_cidr() { echo 172.30.3.0/24; }
    output="$(lab_overview)"
    assert_contains "$output" "┌─ full  [MicroCloud · 1/1 Running]"
    [[ "$output" != *"DR partner"* ]] || fail "Full deployments must not get a training partner"
    grep -qx '"MicroCloud","full","","10.0.0.5","172.30.3.1/24","172.30.3.100","172.30.3.200","8.8.8.8","172.30.3.224/27"' \
        "$LAB_OVERVIEW_DIR/all-labs.csv" || fail "Full MicroCloud CSV changed"
)

# Access values are literal, not printf escape sequences, and never truncated.
(
    value='a-literal-password-with-\n-and-\t'
    output="$(lab_overview_field Password "$value")"
    [[ "$output" == "  │  Password           $value" ]] || fail "Access values must be printed literally"
)

# Empty host: no stale rows or invented addresses, and uninstalled services collapse cleanly with setup menu hints.
(
    tofu() { echo default; }
    lxc() { :; }
    landscape_status() { :; }
    cos_lxc() { :; }
    maas_lxc() { :; }
    CM_STATE_DIR="$TMP/missing-cm"
    COS_ACCESS="$TMP/missing-cos.env"
    MAAS_ACCESS="$TMP/missing-maas.env"
    output="$(lab_overview)"
    for text in "Participant labs (0)" "No participant labs found." \
        "Shared & demo services         0 / 4 (none)" \
        "Not installed" "Cluster Manager (menu 9)" "Landscape (menu 10)" \
        "COS Lite (menu 11)" "MAAS (menu 12)"; do
        assert_contains "$output" "$text"
    done
    [[ "$output" != *"┌─ Cluster Manager"* ]] || fail "Uninstalled services must not render full cards"
    [[ "$(wc -l < "$LAB_OVERVIEW_DIR/all-labs.csv")" == 1 ]] || fail "Empty CSV must have only the header"
)

# A stopped or unfinished service must not be presented as healthy.
(
    lxc() { echo STOPPED; }
    CM_STATE_DIR="$TMP/missing-cm"
    output="$(lab_overview_cluster_manager)"
    assert_contains "$output" "VM state           STOPPED"
    assert_contains "$output" "installation not finished"
    assert_contains "$output" "menu 9 > Install / resume"
)
# Without the generated settings the logins are unknown, so the installation is offered again.
(
    mkdir -p "$TMP/cm-no-settings"
    cp "$CM_STATE_DIR/participant-access.csv" "$TMP/cm-no-settings/"
    CM_STATE_DIR="$TMP/cm-no-settings"
    output="$(lab_overview_cluster_manager)"
    assert_contains "$output" "installation not finished"
    [[ "$output" != *"Password"* ]] || fail "No login may be shown without the settings file"
)
(
    landscape_status() { echo STOPPED; }
    landscape_ip() { fail "Do not query a stopped server's IP"; }
    output="$(lab_overview_landscape)"
    assert_contains "$output" "VM state           STOPPED"
    [[ "$output" != *"Web UI"* ]] || fail "Stopped Landscape must not advertise a current IP"
)
(
    landscape_status() { echo "Landscape status query failed" >&2; return 1; }
    if lab_overview_landscape > "$TMP/failure" 2>&1; then
        fail "A Landscape lookup error must propagate"
    fi
    assert_contains "$(cat "$TMP/failure")" "Landscape status query failed"
)
(
    maas_lxc() { echo STOPPED; }
    MAAS_ACCESS="$TMP/missing-maas.env"
    output="$(lab_overview_maas)"
    assert_contains "$output" "VM state           STOPPED"
    assert_contains "$output" "installation not finished"
    assert_contains "$output" "rerun menu 12"
    [[ "$output" != *"Password"* ]] || fail "An unfinished MAAS must not show credentials"
)
(
    cos_lxc() { echo RUNNING; }
    cat > "$TMP/cos-training.env" <<'EOF'
PROFILE=training
COS_IP=172.31.255.200
GRAFANA_PASSWORD=AdminPassword123456789012
TRAINING_USER=training
TRAINING_PASSWORD=ViewerPassword12345678901
PROM_REMOTE_WRITE_URL=http://172.31.255.200/cos-prometheus-0/api/v1/write
DASHBOARD_PATH=/cos-grafana/d/nodes/nodes
EOF
    COS_ACCESS="$TMP/cos-training.env"
    output="$(lab_overview_cos)"
    for text in "COS Lite training" "Viewer user        training" \
        "Viewer password    ViewerPassword12345678901" \
        "Node dashboard     http://172.31.255.200/cos-grafana/d/nodes/nodes" \
        "Remote write       http://172.31.255.200/cos-prometheus-0/api/v1/write"; do
        assert_contains "$output" "$text"
    done
    python3 - "$output" <<'PY'
import sys
for line in sys.argv[1].splitlines():
    assert len(line) <= 80, f"COS training overview line exceeds 80 columns: {line!r}"
PY
)

(
    landscape_status() { echo RUNNING; }
    landscape_ip() { echo 10.152.20.240; }
    cat > "$TMP/landscape-training.env" <<'EOF'
PROFILE=training
FQDN=landscape.demo.internal
ADMIN_EMAIL=instructor@landscape.internal
ADMIN_PASSWORD=LandscapeTraining1234567
REGISTRATION_KEY=RegKey123456789012345678
EOF
    LANDSCAPE_SETTINGS="$TMP/landscape-training.env"
    output="$(lab_overview_landscape)"
    for text in "Landscape training" "Web UI             https://10.152.20.240/" \
        "Username           instructor@landscape.internal" \
        "Client approval    automatic (with registration key)" \
        "Participant files  ./output/shared-services/landscape/"; do
        assert_contains "$output" "$text"
    done
    python3 - "$output" <<'PY'
import sys
for line in sys.argv[1].splitlines():
    assert len(line) <= 80, f"Landscape training overview line exceeds 80 columns: {line!r}"
PY
)

(
    maas_lxc() { echo RUNNING; }
    cat > "$TMP/maas-training-settings.env" <<'EOF'
PROFILE=training
TARGET_COUNT=4
ADMIN_PASSWORD=MaasTrainingAdmin1234567
EOF
    cat > "$TMP/maas-training-access.env" <<'EOF'
PROFILE=training
MAAS_IP=172.31.12.50
MAAS_VERSION=3.8.0
TARGET_COUNT=4
EOF
    MAAS_SETTINGS="$TMP/maas-training-settings.env"
    MAAS_ACCESS="$TMP/maas-training-access.env"
    output="$(lab_overview_maas)"
    for text in "MAAS training" "Web UI             http://172.31.12.50:5240/MAAS" \
        "Username           admin" "Machines           4 (isolated pools)" \
        "Participant files  ./output/shared-services/maas/"; do
        assert_contains "$output" "$text"
    done
    python3 - "$output" <<'PY'
import sys
for line in sys.argv[1].splitlines():
    assert len(line) <= 80, f"MAAS training overview line exceeds 80 columns: {line!r}"
PY
)

# Student Lab Status & Progress view and Menu 7 submenu (1=details, 2=progress, 3=both).
(
    lab_progress_exec() {
        local inst="$1" script="$2"
        if [[ "$script" == *"u.pro.status.is_attached"* ]]; then
            case "$inst" in
                group2-*) echo "attached" ;;
                *) echo "detached" ;;
            esac
            return 0
        fi
        case "$inst" in
            group1-*) echo "0|snaps only|awaiting init|none|none" ;;
            group2-*) echo "1|ONLINE (3/3 mbr)|UPL+fwd,2i,DR+CM|replicator|enrolled" ;;
            snap-*)   echo "1|Ready (1/1 nodes)|3 default pods|-|-" ;;
            *)        echo "0|not installed|awaiting setup|-|-" ;;
        esac
    }
    prog_out="$(lab_student_progress)"
    for text in "Student Lab Status & Progress" \
        "┌─ Live Classroom Status  [5 labs · 3 running · 2 stopped]" \
        "│  group1      MC training   1/2 part  snaps only           awaiting init      0/1 detach" \
        "│  group2      MC training   1/1 up    ONLINE (3/3 mbr)     UPL+fwd,2i,DR+CM   1/1 attach" \
        "│  group10     MC training   0/0 none  no VMs               -                  -" \
        "│  snap        K8s Snap      1/1 up    Ready (1/1 nodes)    3 default pods     0/1 detach" \
        "Total labs                     5 (3 running, 2 stopped)" \
        "Healthy clusters               2 / 5" \
        "DR / Cluster Manager           1 DR linked, 1 CM enrolled" \
        "Ubuntu Pro attached VMs        1" \
        "Progress CSV                   ${LAB_OVERVIEW_DIR/#"$HOME"/\~}/student-progress.csv"; do
        assert_contains "$prog_out" "$text"
    done
    [[ "$(stat -c %a "$LAB_OVERVIEW_DIR/student-progress.csv")" == "600" ]] ||
        fail "student-progress.csv must be owner-only (0600)"
    assert_contains "$(cat "$LAB_OVERVIEW_DIR/student-progress.csv")" \
        '"group2","MC training","1/1 up","1","ONLINE (3/3 mbr)","UPL+fwd,2i,DR+CM","replicator","enrolled","1","1/1 attach"'

    # Submenu option 2 runs progress; option 3 runs both details and progress.
    sub_out="$(LAB_OVERVIEW_FORCE_MENU=1 lab_overview_menu <<< "2")"
    assert_contains "$sub_out" "1) Environment details & access"
    assert_contains "$sub_out" "2) Student lab status & progress"
    assert_contains "$sub_out" "Student Lab Status & Progress"

    both_out="$(LAB_OVERVIEW_FORCE_MENU=1 lab_overview_menu <<< "3")"
    assert_contains "$both_out" "Instructor services"
    assert_contains "$both_out" "Student Lab Status & Progress"
)

echo "PASS: overview sections, readable node tables, service states, DR pairs and unchanged private CSV"
