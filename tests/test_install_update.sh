#!/bin/bash
# Regression tests for install.sh, global lab-automation launcher, in-place --update,
# state backups, active-lock protection, and main.tf VM image lifecycle protection.
# shellcheck disable=SC2034
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "Expected '$2' in: $1"; }

# 1. Every lxd_instance resource in main.tf must protect existing VMs from UBUNTU_IMAGE replacement.
python3 - "${REPO_ROOT}/main.tf" <<'PY'
import pathlib, re, sys
content = pathlib.Path(sys.argv[1]).read_text()
starts = [m.start() for m in re.finditer(r'^resource\s+"lxd_instance"\s+"([^"]+)"\s*\{', content, flags=re.M)]
assert len(starts) == 6, f"Expected 6 lxd_instance resources in main.tf, found {len(starts)}"
for idx, pos in enumerate(starts):
    end = starts[idx + 1] if idx + 1 < len(starts) else content.find('resource "local_file"', pos)
    block = content[pos:end]
    assert re.search(r'ignore_changes\s*=\s*\[\s*image\s*\]', block), f"Missing ignore_changes = [image] in:\n{block[:200]}"
PY

# 2. Root guard refuses execution immediately.
(
    rc=0
    out="$(INSTALL_EFFECTIVE_EUID=0 bash "${REPO_ROOT}/install.sh" --dir "$TMP/root-dir" --no-prep 2>&1)" || rc=$?
    [[ "$rc" == "1" ]] || fail "Root execution must fail with rc=1, got $rc"
    assert_contains "$out" "Do not run install.sh as root"
    [[ ! -d "$TMP/root-dir" ]] || fail "Root guard must exit before creating install directory"
)

# 3. Piped curl|bash install, global launcher from arbitrary cwd, lock guard, state backup, and in-place --update.
(
    INST_DIR="$TMP/customer-host/lab-automation"
    BIN_DIR="$TMP/bin"
    export LAB_STATE_BACKUP_DIR="$TMP/backups"

    # Simulate `curl -fsSL .../install.sh | bash -s -- ...` (stdin is the script itself; BASH_SOURCE is unset!)
    bash -s -- \
        --source-dir "$REPO_ROOT" \
        --ref "v1.0.0" \
        --dir "$INST_DIR" \
        --bin-dir "$BIN_DIR" \
        --no-prep < "${REPO_ROOT}/install.sh" >/dev/null

    [[ -x "$BIN_DIR/lab-automation" ]] || fail "Global launcher $BIN_DIR/lab-automation must be executable"
    ver_out="$(cd /tmp && "$BIN_DIR/lab-automation" --version)"
    assert_contains "$ver_out" "Canonical Lab Automation"
    assert_contains "$ver_out" "$INST_DIR"

    # Global `lab-automation --help` and every subcommand's `--help` render unified CLI commands
    # with zero references to individual ./orchestrate.sh, ./prep_host.sh, or ./scripts/*.sh paths.
    help_out="$(cd /tmp && "$BIN_DIR/lab-automation" --help)"
    for flag in "lab-automation --prepare" "lab-automation --preflight" "lab-automation --overview" \
        "lab-automation --progress" "lab-automation --cards" "lab-automation --tunnel-users" "lab-automation --remote" \
        "lab-automation --update" "lab-automation --uninstall" "lab-automation -h, --help"; do
        assert_contains "$help_out" "$flag"
    done
    for sub in "" "--prepare" "--preflight" "--overview" "--progress" "--cards" "--tunnel-users" \
        "--start" "--stop" "--reset-demos" "--cache" "--remote" "--update" "--uninstall" "--version"; do
        if [[ -n "$sub" ]]; then
            sub_help="$(cd /tmp && "$BIN_DIR/lab-automation" "$sub" --help)"
        else
            sub_help="$help_out"
        fi
        assert_contains "$sub_help" "lab-automation"
        for leak in "./orchestrate.sh" "prep_host.sh" "./scripts/"; do
            if [[ "$sub_help" == *"$leak"* ]]; then
                fail "Subcommand 'lab-automation ${sub} --help' leaked script path '${leak}': ${sub_help}"
            fi
        done
    done
    prep_help="$(cd /tmp && "$BIN_DIR/lab-automation" --prepare --help)"
    assert_contains "$prep_help" "lab-automation --prepare"
    assert_contains "$prep_help" "Installs LXD, OpenTofu, Ansible"

    # Populate simulated live customer state, inventory, and ./output/ deliverables.
    mkdir -p "$INST_DIR/terraform.tfstate.d/student01_training-microcloud" \
             "$INST_DIR/output/student-kits" \
             "$INST_DIR/output/instructor"
    printf '{"serial":42,"keep":"KEEP_MY_TFSTATE_DATA"}\n' \
        > "$INST_DIR/terraform.tfstate.d/student01_training-microcloud/terraform.tfstate"
    printf 'all: {keep: KEEP_MY_INVENTORY}\n' \
        > "$INST_DIR/inventory_student01_training-microcloud.yaml"
    printf 'KEEP_MY_STUDENT_KIT_ZIP' \
        > "$INST_DIR/output/student-kits/student01-kit.zip"
    chmod 600 "$INST_DIR/output/student-kits/student01-kit.zip"

    # Build a simulated newer release source directory (v1.9.9-sim).
    V2_SRC="$TMP/v2-release-src"
    mkdir -p "$V2_SRC"
    COPYFILE_DISABLE=1 tar -cf - -C "$REPO_ROOT" \
        orchestrate.sh prep_host.sh install.sh versions.env main.tf .terraform.lock.hcl \
        .gitignore README.md CHANGELOG.md playbooks scripts tests docs \
        | tar -xf - -C "$V2_SRC"
    printf '\n# v1.9.9-sim-marker\n' >> "$V2_SRC/orchestrate.sh"

    # 3a. Active OpenTofu lock must block --update without touching files!
    LOCK_PATH="$INST_DIR/terraform.tfstate.d/student01_training-microcloud/.terraform.tfstate.lock.info"
    printf '{"ID":"active-apply"}\n' > "$LOCK_PATH"
    rc=0
    lock_out="$("$BIN_DIR/lab-automation" --update "v1.9.9-sim" --source-dir "$V2_SRC" --bin-dir "$BIN_DIR" 2>&1)" || rc=$?
    [[ "$rc" == "1" ]] || fail "Active state lock must block --update, got rc=$rc"
    assert_contains "$lock_out" "Active OpenTofu state lock detected"
    ! grep -q "v1.9.9-sim-marker" "$INST_DIR/orchestrate.sh" || fail "Blocked update must not modify orchestrate.sh"
    rm -f -- "$LOCK_PATH"

    # 3b. Unlock & run in-place self-update via global launcher `lab-automation --update`.
    upd_out="$(cd /tmp && "$BIN_DIR/lab-automation" --update "v1.9.9-sim" --source-dir "$V2_SRC" --bin-dir "$BIN_DIR" 2>&1)"
    assert_contains "$upd_out" "updated in place (v1.9.9-sim)"
    grep -q "v1.9.9-sim-marker" "$INST_DIR/orchestrate.sh" || fail "Updated orchestrate.sh marker missing"
    assert_contains "$(cd /tmp && "$BIN_DIR/lab-automation" --version)" "v1.9.9-sim"

    # Verify customer state, inventory, and ./output/ were preserved byte-for-byte!
    assert_contains "$(cat "$INST_DIR/terraform.tfstate.d/student01_training-microcloud/terraform.tfstate")" "KEEP_MY_TFSTATE_DATA"
    assert_contains "$(cat "$INST_DIR/inventory_student01_training-microcloud.yaml")" "KEEP_MY_INVENTORY"
    [[ "$(cat "$INST_DIR/output/student-kits/student01-kit.zip")" == "KEEP_MY_STUDENT_KIT_ZIP" ]] ||
        fail "Student kit zip content changed during update!"

    # Verify private timestamped OpenTofu state backup was created with 0700/0600 permissions.
    [[ "$(stat -c %a "$LAB_STATE_BACKUP_DIR")" == "700" ]] || fail "Backup dir must be mode 700"
    backup_file="$(compgen -G "${LAB_STATE_BACKUP_DIR}/tfstate-*.tar.gz" | head -n 1 || true)"
    [[ -f "$backup_file" ]] || fail "Expected tfstate backup tarball in $LAB_STATE_BACKUP_DIR"
    [[ "$(stat -c %a "$backup_file")" == "600" ]] || fail "Backup tarball must be mode 600"
    tar -tzf "$backup_file" | grep -q "terraform.tfstate.d/student01_training-microcloud/terraform.tfstate" ||
        fail "Backup tarball must contain workspace terraform.tfstate"

    # 3c. `lab-automation --prepare` dispatches directly to prep_host.sh inside INSTALL_DIR.
    printf '#!/bin/bash\necho "PREP_DISPATCHED cwd=$PWD args=$*"\n' > "$INST_DIR/prep_host.sh"
    chmod 0755 "$INST_DIR/prep_host.sh"
    prep_run="$(cd /tmp && "$BIN_DIR/lab-automation" --prepare)"
    assert_contains "$prep_run" "PREP_DISPATCHED cwd=${INST_DIR}"

    # 3d. `lab-automation --uninstall` removes launcher while preserving active lab state directory.
    un_out="$(cd /tmp && "$BIN_DIR/lab-automation" --uninstall --bin-dir "$BIN_DIR" 2>&1)"
    [[ ! -e "$BIN_DIR/lab-automation" ]] || fail "Launcher must be removed by --uninstall"
    [[ -f "$INST_DIR/terraform.tfstate.d/student01_training-microcloud/terraform.tfstate" ]] ||
        fail "--uninstall must never delete active OpenTofu workspace state"
    assert_contains "$un_out" "Preserved"
)

echo "PASS: piped install.sh, global lab-automation launcher, lock guard, state backup, in-place --update, and image lifecycle guard"
