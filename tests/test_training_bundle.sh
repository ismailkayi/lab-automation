#!/bin/bash
# Tests for Menu 13 (MicroCloud Training + Shared Services), Cluster Manager
# non-interactive mode, pending-service capacity reservation, and access cards.
# shellcheck disable=SC2034
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../orchestrate.sh
source "${REPO_ROOT}/orchestrate.sh"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "Expected '$2' in '$1'"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "Did not expect '$2' in '$1'"; }
lxc() { fail "Unexpected real LXD call: $*"; }
CM_STATE_DIR="$TMP/isolated-cm"
CM_SETTINGS="$CM_STATE_DIR/settings.env"

# 1. Cluster Manager non-interactive settings (create, grow, never shrink) and --storage + RAM skip.
(
    CM_STATE_DIR="$TMP/cm"
    CM_SETTINGS="$CM_STATE_DIR/settings.env"
    cm_pick_subnet_prefix() { echo "172.31.15"; }
    CM_PARTICIPANT_PREFIX=team CM_PARTICIPANT_COUNT=4 cm_prepare_settings
    [[ "$(stat -c %a "$CM_SETTINGS")" == "600" ]] || fail "CM settings must be private"
    grep -qx 'PARTICIPANT_PREFIX=team' "$CM_SETTINGS" || fail "Prefix must be saved"
    grep -qx 'PARTICIPANT_COUNT=4' "$CM_SETTINGS" || fail "Count must be saved"

    # Growing count succeeds; requesting fewer preserves existing accounts.
    CM_PARTICIPANT_COUNT=6 cm_prepare_settings
    grep -qx 'PARTICIPANT_COUNT=6' "$CM_SETTINGS" || fail "Count must grow to 6"
    CM_PARTICIPANT_COUNT=2 cm_prepare_settings
    grep -qx 'PARTICIPANT_COUNT=6' "$CM_SETTINGS" || fail "Existing CM accounts must never shrink"

    # CM_SKIP_RAM_PROMPT=1 skips low-RAM prompt and passes --storage when LXD_STORAGE_POOL is set.
    export LXD_STORAGE_POOL=fast-pool
    CM_VM_IMAGE=ubuntu:test-image
    awk() { echo 8; }
    sleep() { :; }
    : > "$TMP/calls"
    cm_lxc() {
        echo "$*" >> "$TMP/calls"
        case "$1 $2" in
            "network show" | "info local:lab-cluster-manager") return 1 ;;
        esac
    }
    CM_SKIP_RAM_PROMPT=1 cm_ensure_infrastructure > /dev/null
    assert_contains "$(cat "$TMP/calls")" "launch ubuntu:test-image local:lab-cluster-manager --vm --network lab-cmbr0 --storage fast-pool"
)

# 2. BATCH_RESERVED_CPU / BATCH_RESERVED_MEMORY_MIB are added into get_batch_capacity.
(
    get_host_cpu_count() { echo 32; }
    get_host_memory_mib() { echo 65536; }
    get_existing_lxd_commitments() { echo "4 8192"; }
    read -r _ _ _ _ cpu mem < <(BATCH_RESERVED_CPU=18 BATCH_RESERVED_MEMORY_MIB=43008 get_batch_capacity)
    [[ "$cpu" == "22" && "$mem" == "51200" ]] ||
        fail "Pending service reservation must be included in batch capacity (got cpu=$cpu mem=$mem)"
)

# 3. Prerequisite checks refuse demo-profile services and missing KVM.
(
    TB_USE_CM=1 TB_USE_LANDSCAPE=1 TB_USE_COS=1 TB_USE_MAAS=1
    tb_lxc() { return 1; }
    landscape_saved_profile() { echo "demo"; }
    cos_saved_profile() { echo ""; }
    maas_saved_profile() { echo ""; }
    maas_check_kvm() { :; }
    if output="$(tb_check_prerequisites 2>&1)"; then
        fail "A Landscape demo must block Menu 13 when Landscape is selected"
    fi
    assert_contains "$output" "Landscape is currently installed with the 'demo' profile"

    landscape_saved_profile() { echo "training"; }
    cos_saved_profile() { echo "demo"; }
    if output="$(tb_check_prerequisites 2>&1)"; then
        fail "A COS demo must block Menu 13 when COS is selected"
    fi
    assert_contains "$output" "COS Lite is currently installed with the 'demo' profile"

    cos_saved_profile() { echo ""; }
    maas_saved_profile() { echo "demo"; }
    if output="$(tb_check_prerequisites 2>&1)"; then
        fail "A MAAS demo must block Menu 13 when MAAS is selected"
    fi
    assert_contains "$output" "MAAS is currently installed with the 'demo' profile"

    maas_saved_profile() { echo ""; }
    maas_check_kvm() { return 1; }
    if tb_check_prerequisites >/dev/null 2>&1; then
        fail "Missing KVM must block Menu 13 when MAAS is selected"
    fi
    TB_USE_MAAS=0
    tb_check_prerequisites
)

# 4. Pending service resource calculation skips already-existing VMs and scales MAAS.
(
    TB_USE_CM=1 TB_USE_LANDSCAPE=1 TB_USE_COS=1 TB_USE_MAAS=1 TB_MAAS_COUNT=3
    MAAS_CPU_OVERRIDDEN="" MAAS_MEMORY_OVERRIDDEN="" MAAS_DISK_OVERRIDDEN=""
    tb_lxc() { return 1; }
    read -r cpu mem_mib disk_gib < <(tb_compute_pending_service_resources)
    # CM (6/12/80) + Landscape (2/8/40) + COS (4/12/60) + MAAS 3 targets (6/14/120) = 18 vCPU, 46 GiB, 300 GiB
    [[ "$cpu" == "18" && "$mem_mib" == "$((46 * 1024))" && "$disk_gib" == "300" ]] ||
        fail "Unexpected all-new service budget: $cpu $mem_mib $disk_gib"

    # Existing lab-cluster-manager is excluded from pending budget.
    tb_lxc() { [[ "$*" == "info local:lab-cluster-manager" ]]; }
    read -r cpu mem_mib disk_gib < <(tb_compute_pending_service_resources)
    [[ "$cpu" == "12" && "$mem_mib" == "$((34 * 1024))" && "$disk_gib" == "220" ]] ||
        fail "Existing CM VM must not be double-counted: $cpu $mem_mib $disk_gib"
)

# 5. Access cards: permissions, DR pairs, MAAS pair mapping, and no admin password leak in student cards.
(
    TRAINING_ACCESS_DIR="$TMP/access"
    TRAINING_CARDS_DIR="$TRAINING_ACCESS_DIR/cards"
    TRAINING_INSTRUCTOR_SUMMARY="$TRAINING_ACCESS_DIR/instructor-summary.txt"
    CM_STATE_DIR="$TMP/cm-cards"
    LANDSCAPE_SETTINGS="$TMP/ls-cards.env"
    LANDSCAPE_REGISTER_SCRIPT="$TMP/register-node.sh"
    COS_SETTINGS="$TMP/cos-cards-settings.env"
    COS_ACCESS="$TMP/cos-cards-access.env"
    MAAS_SETTINGS="$TMP/maas-cards-settings.env"
    MAAS_ACCESS="$TMP/maas-cards-access.env"
    MAAS_PARTICIPANT_CSV="$TMP/maas-cards.csv"
    mkdir -p "$CM_STATE_DIR"

    cat > "$CM_STATE_DIR/settings.env" <<'EOF'
SUBNET_PREFIX=172.31.0
PARTICIPANT_PREFIX=student
PARTICIPANT_COUNT=4
INSTRUCTOR_PASSWORD=CmAdminSecret999
KEYCLOAK_ADMIN_PASSWORD=KcAdminSecret999
OIDC_CLIENT_SECRET=OidcSecret999
EOF
    cat > "$CM_STATE_DIR/participant-access.csv" <<'EOF'
username,password,cluster_manager_url,keycloak_url
student01,admingroup1,https://172.31.0.220,http://172.31.0.210:8080
student02,admingroup2,https://172.31.0.220,http://172.31.0.210:8080
student03,admingroup3,https://172.31.0.220,http://172.31.0.210:8080
student04,admingroup4,https://172.31.0.220,http://172.31.0.210:8080
EOF
    cat > "$LANDSCAPE_SETTINGS" <<'EOF'
PROFILE=training
FQDN=landscape.demo.internal
ADMIN_EMAIL=instructor@landscape.internal
ADMIN_PASSWORD=LsClassPass123
REGISTRATION_KEY=RegKey123
EOF
    cat > "$COS_SETTINGS" <<'EOF'
PROFILE=training
SUBNET_PREFIX=172.31.1
EOF
    cat > "$COS_ACCESS" <<'EOF'
PROFILE=training
COS_IP=172.31.1.200
GRAFANA_PASSWORD=CosAdminSecret999
TRAINING_USER=training
TRAINING_PASSWORD=CosViewerPass123
PROM_REMOTE_WRITE_URL=http://172.31.1.200/cos-prometheus-0/api/v1/write
DASHBOARD_PATH=/cos-grafana/d/nodes/nodes
EOF
    cat > "$MAAS_SETTINGS" <<'EOF'
PROFILE=training
TARGET_COUNT=2
ADMIN_PASSWORD=MaasAdminSecret999
EOF
    cat > "$MAAS_ACCESS" <<'EOF'
PROFILE=training
MAAS_IP=172.31.2.50
MAAS_VERSION=3.8.0
TARGET_COUNT=2
EOF

    lab_overview_list_labs() {
        printf 'student01 student01_training-microcloud microcloud training\n'
        printf 'student02 student02_training-microcloud microcloud training\n'
        printf 'student03 student03_training-microcloud microcloud training\n'
        printf 'student04 student04_training-microcloud microcloud training\n'
    }
    lab_overview_nodes() { echo "node-1|RUNNING|10.0.0.10"; }
    get_microcloud_uplink_cidr() {
        case "$1" in
            student01_*) echo "172.30.1.0/24" ;;
            student02_*) echo "172.30.2.0/24" ;;
            student03_*) echo "172.30.3.0/24" ;;
            student04_*) echo "172.30.4.0/24" ;;
        esac
    }
    landscape_ip() { echo "10.0.0.50"; }
    SSH_KEY_PATH="$TMP/test_id_rsa_lab"
    printf 'PRIVATE-SSH-KEY-FOR-KIT\n' > "$SSH_KEY_PATH"
    chmod 600 "$SSH_KEY_PATH"
    LANDSCAPE_CA_FILE="$TMP/landscape-ca.pem"
    printf 'BEGIN-CA-CERT\n' > "$LANDSCAPE_CA_FILE"
    printf '#!/bin/bash\necho register\n' > "$LANDSCAPE_REGISTER_SCRIPT"
    TB_HOST_USER="labadmin"
    TB_HOST_ADDRESS="203.0.113.10"

    tb_write_access_cards

    [[ "$(stat -c %a "$TRAINING_ACCESS_DIR")" == "700" ]] || fail "Access dir must be 700"
    [[ "$(stat -c %a "$TRAINING_CARDS_DIR")" == "700" ]] || fail "Cards dir must be 700"
    [[ "$(stat -c %a "$(tb_kits_dir)")" == "700" ]] || fail "Kits dir must be 700"
    [[ "$(stat -c %a "$TRAINING_INSTRUCTOR_SUMMARY")" == "600" ]] || fail "Instructor summary must be 600"
    summary="$(cat "$TRAINING_INSTRUCTOR_SUMMARY")"
    assert_contains "$summary" "CmAdminSecret999"
    assert_contains "$summary" "CosAdminSecret999"
    assert_contains "$summary" "MaasAdminSecret999"
    assert_contains "$summary" "Participant kits: $(tb_kits_dir)"
    assert_contains "$summary" "sshuttle -r labadmin@203.0.113.10 10.0.0.0/24 172.30.1.0/24 172.30.2.0/24 172.30.3.0/24 172.30.4.0/24 172.31.0.0/24 172.31.1.0/24 172.31.2.0/24"

    for s in student01 student02 student03 student04; do
        card="$TRAINING_CARDS_DIR/${s}.txt"
        kit="$(tb_kits_dir)/${s}-kit.zip"
        [[ "$(stat -c %a "$card")" == "600" ]] || fail "Card ${s} must be 600"
        [[ "$(stat -c %a "$kit")" == "600" ]] || fail "Kit ${s}-kit.zip must be 600"
        body="$(cat "$card")"
        assert_not_contains "$body" "CmAdminSecret999"
        assert_not_contains "$body" "KcAdminSecret999"
        assert_not_contains "$body" "CosAdminSecret999"
        assert_not_contains "$body" "MaasAdminSecret999"
    done

    python3 - "$(tb_kits_dir)/student01-kit.zip" "$TMP/unzipped-kit" <<'PY'
import os, stat, sys, zipfile
zip_path, out_dir = sys.argv[1], sys.argv[2]
os.makedirs(out_dir, exist_ok=True)
with zipfile.ZipFile(zip_path) as zf:
    modes = {zi.filename: (zi.external_attr >> 16) & 0o777 for zi in zf.infolist()}
    assert modes["student01-kit/student01-access-card.txt"] == 0o600, modes
    assert modes["student01-kit/id_rsa_lab"] == 0o600, modes
    assert modes["student01-kit/connect.sh"] == 0o755, modes
    assert modes["student01-kit/connect.ps1"] == 0o644, modes
    assert modes["student01-kit/register-node.sh"] == 0o755, modes
    assert modes["student01-kit/landscape-server-ca.pem"] == 0o644, modes
    assert modes["student01-kit/otelcol-cos.yaml"] == 0o644, modes
    otel = zf.read("student01-kit/otelcol-cos.yaml").decode()
    assert 'lab_id: "student01"' in otel, otel
    ps1 = zf.read("student01-kit/connect.ps1").decode()
    assert "Alias = 'node-1'" in ps1 and "10.0.0.10" in ps1, ps1
    for zi in zf.infolist():
        text = zf.read(zi.filename).decode()
        for secret in ("CmAdminSecret999", "KcAdminSecret999", "CosAdminSecret999", "MaasAdminSecret999"):
            assert secret not in text, f"Secret {secret} leaked in {zi.filename}"
        zf.extract(zi, out_dir)
        os.chmod(os.path.join(out_dir, zi.filename), (zi.external_attr >> 16) & 0o777)
PY

    kit_root="$TMP/unzipped-kit/student01-kit"
    bash -n "$kit_root/connect.sh"
    mkdir -p "$TMP/mock-ssh-bin"
    cat > "$TMP/mock-ssh-bin/ssh" <<'EOF'
#!/bin/bash
echo "mock-ssh $*" >> "${MOCK_SSH_LOG}"
echo "student01-node-1"
EOF
    chmod +x "$TMP/mock-ssh-bin/ssh"
    # Simulate a GUI unzip tool resetting id_rsa_lab to 0644; connect.sh must restore 0600 automatically.
    chmod 644 "$kit_root/id_rsa_lab"
    : > "$TMP/mock-ssh.log"
    list_out="$(PATH="$TMP/mock-ssh-bin:$PATH" "$kit_root/connect.sh" list)"
    assert_contains "$list_out" "node-1"
    assert_contains "$list_out" "10.0.0.10"
    check_out="$(MOCK_SSH_LOG="$TMP/mock-ssh.log" PATH="$TMP/mock-ssh-bin:$PATH" "$kit_root/connect.sh" check)"
    [[ "$(stat -c %a "$kit_root/id_rsa_lab")" == "600" ]] || fail "connect.sh check must fix id_rsa_lab mode to 600"
    assert_contains "$check_out" "[OK]   node-1"
    PATH="$TMP/mock-ssh-bin:$PATH" MOCK_SSH_LOG="$TMP/mock-ssh.log" "$kit_root/connect.sh" 1 lxc list >/dev/null
    PATH="$TMP/mock-ssh-bin:$PATH" MOCK_SSH_LOG="$TMP/mock-ssh.log" "$kit_root/connect.sh" tunnel socks 2080 >/dev/null
    ssh_calls="$(cat "$TMP/mock-ssh.log")"
    assert_contains "$ssh_calls" "IdentitiesOnly=yes"
    assert_contains "$ssh_calls" "ubuntu@10.0.0.10 lxc list"
    assert_contains "$ssh_calls" "-D 2080 -N -l labadmin 203.0.113.10"

    # DR pairing + SSH tunnel CIDRs (own + partner uplink + mgmt + shared services) + MAAS slots.
    card1="$(cat "$TRAINING_CARDS_DIR/student01.txt")"
    assert_contains "$card1" "DR Partner: student02"
    assert_contains "$card1" 'sshuttle -r labadmin@203.0.113.10 --ssh-cmd "ssh -i ~/.ssh/id_rsa_lab" 10.0.0.0/24 172.30.1.0/24 172.30.2.0/24 172.31.0.0/24 172.31.1.0/24 172.31.2.0/24'
    assert_contains "$card1" "ssh -i ~/.ssh/id_rsa_lab -D 1080 -N labadmin@203.0.113.10"
    assert_not_contains "$card1" "172.30.3.0/24"
    assert_contains "$card1" "lab01 / admingroup1"
    assert_contains "$(cat "$TRAINING_CARDS_DIR/student02.txt")" "lab01 / admingroup1"
    assert_contains "$(cat "$TRAINING_CARDS_DIR/student03.txt")" "lab02 / admingroup2"
    assert_contains "$(cat "$TRAINING_CARDS_DIR/student04.txt")" "lab02 / admingroup2"
    assert_contains "$card1" "sudo bash register-node.sh student01"
    assert_contains "$card1" "CosViewerPass123"
    assert_contains "$card1" 'lab_id: "student01"'
    assert_contains "$card1" "sudo snap start --enable opentelemetry-collector"

    # Optional --pro-tokens / TB_PRO_TOKENS_FILE injects one personal token per student without leaking others.
    printf '# Classroom Ubuntu Pro tokens\nProTokenAlpha001\nProTokenBravo002\nProTokenCharl003\nProTokenDelta004\n' > "$TMP/pro-tokens.txt"
    chmod 600 "$TMP/pro-tokens.txt"
    TB_PRO_TOKENS_FILE="$TMP/pro-tokens.txt" tb_write_access_cards
    card1="$(cat "$TRAINING_CARDS_DIR/student01.txt")"
    card2="$(cat "$TRAINING_CARDS_DIR/student02.txt")"
    assert_contains "$card1" "sudo pro attach ProTokenAlpha001"
    assert_not_contains "$card1" "ProTokenBravo002"
    assert_contains "$card2" "sudo pro attach ProTokenBravo002"
    assert_not_contains "$card2" "ProTokenAlpha001"
    assert_contains "$(cat "$TRAINING_INSTRUCTOR_SUMMARY")" "student01: ProTokenAlpha001"

    # Too few tokens or invalid characters must fail cleanly.
    printf 'ProTokenOnlyOne1\n' > "$TMP/too-few.txt"
    chmod 600 "$TMP/too-few.txt"
    if TB_PRO_TOKENS_FILE="$TMP/too-few.txt" tb_write_access_cards >/dev/null 2>&1; then
        fail "Too few Ubuntu Pro tokens must fail"
    fi
    printf 'bad token with spaces\n' > "$TMP/bad-tokens.txt"
    chmod 600 "$TMP/bad-tokens.txt"
    if tb_validate_pro_tokens_file "$TMP/bad-tokens.txt" 1 >/dev/null 2>&1; then
        fail "Invalid Ubuntu Pro token characters must fail"
    fi

    # Stale cards & zip kits from earlier larger runs are cleaned up when regenerating for fewer labs.
    touch "$TRAINING_CARDS_DIR/stale99.txt" "$(tb_kits_dir)/stale99-kit.zip"
    TB_PRO_TOKENS_FILE="" tb_write_access_cards
    [[ ! -e "$TRAINING_CARDS_DIR/stale99.txt" && ! -e "$(tb_kits_dir)/stale99-kit.zip" ]] ||
        fail "Stale access cards and kits must be removed"
)

# 6. Prefix validation & Cluster Manager prefix mismatch protection.
(
    CM_SETTINGS="$TMP/cm-mismatch.env"
    printf 'PARTICIPANT_PREFIX=group\nPARTICIPANT_COUNT=4\n' > "$CM_SETTINGS"
    TB_USE_CM=1 TB_USE_LANDSCAPE=0 TB_USE_COS=0 TB_USE_MAAS=0 TB_PREFIX=student
    if output="$(tb_check_prerequisites 2>&1)"; then
        fail "Mismatched Cluster Manager prefix must be refused up front"
    fi
    assert_contains "$output" "already configured with prefix 'group'"
    rm -f "$CM_SETTINGS"

    if tb_collect_inputs <<< $'1badprefix\n' >/dev/null 2>&1; then
        fail "A prefix starting with a digit must be rejected at input collection"
    fi
)

# 7. training_bundle_install runs MAAS first, uses batch sizing even for N=1, reserves Landscape IP, and stops on cancel.
(
    CM_SETTINGS="$TMP/no-cm.env"
    MAAS_SETTINGS="$TMP/no-maas.env"
    TRAINING_INSTRUCTOR_SUMMARY="$TMP/summary.txt"
    TRAINING_CARDS_DIR="$TMP/cards"
    tb_lxc() { return 1; }
    landscape_saved_profile() { echo ""; }
    cos_saved_profile() { echo ""; }
    maas_saved_profile() { echo ""; }
    maas_check_kvm() { :; }
    configure_microcloud_batch_network_mode() { echo "net" >> "$TMP/calls"; }
    configure_microcloud_sizing() { echo "sizing $1 scope=${DEPLOYMENT_SCOPE} reserved=${BATCH_RESERVED_CPU}/${BATCH_RESERVED_MEMORY_MIB}/ips=${BATCH_RESERVED_MGMT_IPS}" >> "$TMP/calls"; }
    validate_batch_resource_names() { :; }
    validate_batch_existing_workspaces() { :; }
    print_batch_capacity_plan() { echo "plan" >> "$TMP/calls"; }
    cm_install() { echo "cm ${CM_PARTICIPANT_PREFIX}:${CM_PARTICIPANT_COUNT}:skip=${SKIP_RESOURCE_PROMPT}" >> "$TMP/calls"; }
    landscape_install() { echo "landscape ${LANDSCAPE_PROFILE}:skip=${SKIP_RESOURCE_PROMPT}" >> "$TMP/calls"; }
    cos_install() { echo "cos ${COS_PROFILE}:skip=${SKIP_RESOURCE_PROMPT}" >> "$TMP/calls"; }
    maas_install() { echo "maas ${MAAS_PROFILE}:${MAAS_TARGET_COUNT}:skip=${SKIP_RESOURCE_PROMPT}" >> "$TMP/calls"; }
    run_batch_deployments() { echo "batch ${BATCH_LAB_COUNT} reserved=${BATCH_RESERVED_CPU}/${BATCH_RESERVED_MEMORY_MIB}/ips=${BATCH_RESERVED_MGMT_IPS}" >> "$TMP/calls"; }
    tb_write_access_cards() { echo "cards" >> "$TMP/calls"; }
    lab_overview() { echo "overview" >> "$TMP/calls"; }

    # Prefix=student, 1 lab (still uses batch sizing!), 3 nodes, 1=all services, 1 MAAS machine, y=confirm
    : > "$TMP/calls"
    output="$(training_bundle_install <<< $'student\n1\n3\n1\n1\ny')"
    assert_contains "$output" "Complete training environment is ready"
    calls="$(cat "$TMP/calls")"
    assert_contains "$calls" "sizing 3 scope=batch reserved=18/43008/ips=1"
    assert_contains "$calls" $'maas training:1:skip=1\ncm student:1:skip=1\nlandscape training:skip=1\ncos training:skip=1\nbatch 1 reserved=0/0/ips=0\ncards\noverview'

    # Cancelling at confirmation installs nothing.
    : > "$TMP/calls"
    output="$(training_bundle_install <<< $'student\n2\n3\n1\n1\nn')"
    assert_contains "$output" "Cancelled."
    assert_not_contains "$(cat "$TMP/calls")" "maas "
    assert_not_contains "$(cat "$TMP/calls")" "batch 2"
)

# 8. Universal training access cards: K8s Snap-only, K8s Juju-only, combined 7-day (MC+Snap+Juju),
#    and partial destroy refresh keeping remaining training labs on the card.
(
    TRAINING_ACCESS_DIR="$TMP/universal-access"
    TRAINING_CARDS_DIR="$TRAINING_ACCESS_DIR/cards"
    TRAINING_INSTRUCTOR_SUMMARY="$TRAINING_ACCESS_DIR/instructor-summary.txt"
    CM_STATE_DIR="$TMP/no-cm-dir"
    LANDSCAPE_SETTINGS="$TMP/no-ls.env"
    COS_ACCESS="$TMP/no-cos.env"
    MAAS_SETTINGS="$TMP/no-maas.env"
    MAAS_ACCESS="$TMP/no-maas-acc.env"
    TB_HOST_USER="instructor"
    TB_HOST_ADDRESS="198.51.100.20"

    # 8a. K8s Snap-only training class
    lab_overview_list_labs() {
        printf 'student01 student01_training-k8s-snap k8s-snap training\n'
    }
    lab_overview_nodes() {
        printf 'cp-1|RUNNING|10.10.0.11\nworker-1|RUNNING|10.10.0.12\n'
    }
    tb_write_access_cards
    snap_card="$(cat "$TRAINING_CARDS_DIR/student01.txt")"
    assert_contains "$snap_card" "Assigned Labs:           Canonical K8s (Snap)"
    assert_contains "$snap_card" "Canonical Kubernetes — Snap Training Lab"
    assert_contains "$snap_card" "Control plane"
    assert_contains "$snap_card" "Worker"
    assert_contains "$snap_card" "sudo snap install k8s --channel=${K8S_CHANNEL} --classic"
    assert_contains "$snap_card" "Bootstrap node:     cp-1 (10.10.0.11)"
    assert_contains "$snap_card" 'sshuttle -r instructor@198.51.100.20 --ssh-cmd "ssh -i ~/.ssh/id_rsa_lab" 10.10.0.0/24'
    assert_not_contains "$snap_card" "DR Partner"
    assert_not_contains "$snap_card" "Shared Classroom Services"

    # 8b. K8s Juju-only training class
    lab_overview_list_labs() {
        printf 'student01 student01_training-k8s-juju k8s-juju training\n'
    }
    lab_overview_nodes() {
        printf 'ctrl|RUNNING|10.10.0.20\ncp-1|RUNNING|10.10.0.21\nworker-1|RUNNING|10.10.0.22\n'
    }
    tb_write_access_cards
    juju_card="$(cat "$TRAINING_CARDS_DIR/student01.txt")"
    assert_contains "$juju_card" "Assigned Labs:           Canonical K8s (Juju)"
    assert_contains "$juju_card" "Canonical Kubernetes — Juju Training Lab"
    assert_contains "$juju_card" "Juju controller"
    assert_contains "$juju_card" "Controller login:   ssh -i ~/.ssh/id_rsa_lab ubuntu@10.10.0.20"
    assert_contains "$juju_card" "Manual cloud hosts: ssh:ubuntu@10.10.0.21 (cp-1), ssh:ubuntu@10.10.0.22 (worker-1)"

    # 8c. Combined 7-day class: MicroCloud + K8s Snap + K8s Juju for student01 (plus student02 partner)
    lab_overview_list_labs() {
        printf 'student01 student01_training-microcloud microcloud training\n'
        printf 'student01 student01_training-k8s-snap k8s-snap training\n'
        printf 'student01 student01_training-k8s-juju k8s-juju training\n'
        printf 'student02 student02_training-microcloud microcloud training\n'
    }
    lab_overview_nodes() {
        case "$1" in
            student01-training-microcloud-*) printf 'node-1|RUNNING|10.10.0.5\n' ;;
            student02-training-microcloud-*) printf 'node-1|RUNNING|10.10.0.6\n' ;;
            student01-training-k8s-snap-*)   printf 'cp-1|RUNNING|10.10.0.11\nworker-1|RUNNING|10.10.0.12\n' ;;
            student01-training-k8s-juju-*)   printf 'ctrl|RUNNING|10.10.0.20\ncp-1|RUNNING|10.10.0.21\n' ;;
        esac
    }
    get_microcloud_uplink_cidr() {
        case "$1" in
            student01_*) echo "172.30.1.0/24" ;;
            student02_*) echo "172.30.2.0/24" ;;
        esac
    }
    tb_write_access_cards
    combo_card="$(cat "$TRAINING_CARDS_DIR/student01.txt")"
    assert_contains "$combo_card" "Assigned Labs:           MicroCloud 3 LTS, Canonical K8s (Snap), Canonical K8s (Juju)"
    assert_contains "$combo_card" "2. MicroCloud Training Lab"
    assert_contains "$combo_card" "partner node IPs: 10.10.0.6"
    assert_contains "$combo_card" "3. Canonical Kubernetes — Snap Training Lab"
    assert_contains "$combo_card" "4. Canonical Kubernetes — Juju Training Lab"
    assert_contains "$(cat "$TRAINING_INSTRUCTOR_SUMMARY")" "Participants:     2 (MicroCloud: 2, K8s Snap: 1, K8s Juju: 1)"
    python3 - "$(tb_kits_dir)/student01-kit.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    sh = zf.read("student01-kit/connect.sh").decode()
    for expected in ("node-1|mc-node-1,1|MicroCloud|10.10.0.5",
                     "snap-cp-1||K8s Snap|10.10.0.11",
                     "ctrl|juju-ctrl|K8s Juju|10.10.0.20",
                     "juju-cp-1||K8s Juju|10.10.0.21"):
        assert expected in sh, f"Missing {expected!r} in combined connect.sh"
PY

    # 8d. Destroying MicroCloud lab while K8s Snap & Juju remain refreshes student01.txt instead of deleting it.
    destroy_environment() { :; }
    get_microcloud_node_count_from_state() { echo 3; }
    tofu() {
        [[ "$*" == "workspace list" ]] || fail "Unexpected tofu call: $*"
        printf '  default\n  student01_training-k8s-snap\n  student01_training-k8s-juju\n'
    }
    lab_overview_list_labs() {
        printf 'student01 student01_training-k8s-snap k8s-snap training\n'
        printf 'student01 student01_training-k8s-juju k8s-juju training\n'
    }
    destroy_workspace_by_name "student01_training-microcloud" >/dev/null
    [[ -f "$TRAINING_CARDS_DIR/student01.txt" ]] || fail "Card must remain when student01 still has K8s training labs"
    after_card="$(cat "$TRAINING_CARDS_DIR/student01.txt")"
    assert_not_contains "$after_card" "MicroCloud Training Lab"
    assert_contains "$after_card" "Canonical Kubernetes — Snap Training Lab"
    assert_contains "$after_card" "Canonical Kubernetes — Juju Training Lab"

    # 8e. Demo-profile Cluster Manager is refused by Menu 8 prerequisites and omitted from student cards.
    mkdir -p "$TMP/cm-demo-state"
    CM_STATE_DIR="$TMP/cm-demo-state"
    CM_SETTINGS="$CM_STATE_DIR/settings.env"
    cat > "$CM_SETTINGS" <<'EOF'
PROFILE=demo
SUBNET_PREFIX=172.31.40
PARTICIPANT_PREFIX=demo
PARTICIPANT_COUNT=0
INSTRUCTOR_PASSWORD=InstDemoPw
KEYCLOAK_ADMIN_PASSWORD=KcDemoPw
EOF
    TB_USE_CM=1 TB_USE_LANDSCAPE=0 TB_USE_COS=0 TB_USE_MAAS=0 TB_PREFIX=student
    if out="$(tb_check_prerequisites 2>&1)"; then
        fail "Demo Cluster Manager must be rejected by Menu 8 prerequisites"
    fi
    assert_contains "$out" "Cluster Manager is currently installed with the 'demo' profile"

    lab_overview_list_labs() {
        printf 'student01 student01_training-microcloud microcloud training\n'
    }
    lab_overview_nodes() { printf 'node-1|Running|10.10.0.5\n'; }
    get_microcloud_uplink_cidr() { echo "172.30.1.0/24"; }
    tb_write_access_cards
    assert_not_contains "$(cat "$TRAINING_CARDS_DIR/student01.txt")" "[Cluster Manager]"
)

# 9. Menu 8 wiring in orchestrate.sh.
grep -q '^[[:space:]]*echo "  8) MicroCloud Classroom Bundle' "${REPO_ROOT}/orchestrate.sh" ||
    fail "Menu option 8 must offer MicroCloud Classroom Bundle"
grep -A2 'action" == "8"' "${REPO_ROOT}/orchestrate.sh" | grep -q training_bundle_install ||
    fail "Option 8 must call training_bundle_install"

echo "PASS: Menu 8 classroom bundle, CM non-interactive/storage, capacity reservation, conflict guards, access cards and menu wiring"
