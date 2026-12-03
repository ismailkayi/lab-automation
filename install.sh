#!/usr/bin/env bash
# One-line installer & non-destructive in-place updater for Canonical Lab Automation.
#
# Fresh install on an Ubuntu Server:
#   curl -fsSL https://raw.githubusercontent.com/ismailkayi/lab-automation/main/install.sh | bash
#
# In-place update (preserves all running VMs, OpenTofu workspaces/state, inventories, and ./output/):
#   lab-automation --update [v1.1.0 | main | staging]

set -euo pipefail

BLUE='\033[0;34m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }

REPO_SLUG="${LAB_AUTOMATION_REPO:-ismailkayi/lab-automation}"
INSTALL_DIR="${LAB_AUTOMATION_DIR:-$HOME/lab-automation}"
TARGET_REF=""
SOURCE_DIR=""
BIN_DIR=""
USER_BIN=0
INSTALL_LAUNCHER=1
PREP_MODE="auto"   # auto | always | never
FORCE_UPDATE=0
UNINSTALL=0

print_installer_usage() {
    cat <<'EOF'
Usage:
  curl -fsSL https://raw.githubusercontent.com/ismailkayi/lab-automation/main/install.sh | bash
  ./install.sh [options]

Options:
  --ref, --branch REF       Git tag or branch to install/update to (default: current branch, else main)
  --dir DIR                 Target installation directory (default: ~/lab-automation)
  --source-dir DIR          Install/update from a local directory instead of GitHub (offline/air-gapped)
  --bin-dir DIR             Directory for the 'lab-automation' CLI launcher (default: /usr/local/bin)
  --user-bin                Install launcher into ~/.local/bin without sudo
  --no-launcher             Skip installing/updating the global 'lab-automation' command
  --prep                    Always run host preparation (lab-automation --prepare) after syncing files
  --no-prep                 Skip host preparation (reconciles 'tofu init' silently if already initialized)
  --force                   Overwrite modified tracked code files during update (never touches state/output)
  --uninstall               Remove the global 'lab-automation' launcher (preserves active lab state)
  -h, --help                Show this help message
EOF
}

parse_installer_args() {
    while (( $# > 0 )); do
        case "$1" in
            --ref | --branch)
                [[ -n "${2:-}" ]] || { log_error "$1 requires a branch or tag name."; exit 1; }
                TARGET_REF="$2"
                shift 2
                ;;
            --dir)
                [[ -n "${2:-}" ]] || { log_error "--dir requires a directory path."; exit 1; }
                INSTALL_DIR="$2"
                shift 2
                ;;
            --source-dir)
                [[ -n "${2:-}" ]] || { log_error "--source-dir requires a directory path."; exit 1; }
                SOURCE_DIR="$2"
                shift 2
                ;;
            --bin-dir)
                [[ -n "${2:-}" ]] || { log_error "--bin-dir requires a directory path."; exit 1; }
                BIN_DIR="$2"
                shift 2
                ;;
            --user-bin)
                USER_BIN=1
                shift
                ;;
            --no-launcher)
                INSTALL_LAUNCHER=0
                shift
                ;;
            --prep)
                PREP_MODE="always"
                shift
                ;;
            --no-prep)
                PREP_MODE="never"
                shift
                ;;
            --force)
                FORCE_UPDATE=1
                shift
                ;;
            --uninstall)
                UNINSTALL=1
                shift
                ;;
            -h | --help)
                print_installer_usage
                exit 0
                ;;
            *)
                log_error "Unknown installer option: $1"
                print_installer_usage >&2
                exit 1
                ;;
        esac
    done
}

check_non_root() {
    local effective_euid="${INSTALL_EFFECTIVE_EUID:-$EUID}"
    if (( effective_euid == 0 )); then
        log_error "Do not run install.sh as root or with sudo."
        log_error "Run it as your regular sudo user (e.g. ubuntu); it will request sudo only when needed."
        exit 1
    fi
}

# Ensures no OpenTofu lock or active tofu/ansible-playbook process is running inside INSTALL_DIR.
check_no_active_operations() {
    local dir="$1" lock_file=""
    [[ -d "$dir" ]] || return 0

    for lock_file in "$dir/.terraform.tfstate.lock.info" "$dir"/terraform.tfstate.d/*/.terraform.tfstate.lock.info; do
        if [[ -e "$lock_file" ]]; then
            log_error "Active OpenTofu state lock detected: ${lock_file}"
            log_error "Wait for the running deployment/destroy to finish before updating."
            exit 1
        fi
    done

    if command -v python3 >/dev/null 2>&1; then
        if ! python3 - "$dir" <<'PY'; then
import os, sys
target = os.path.realpath(sys.argv[1])
my_pid = os.getpid()
for entry in os.listdir("/proc"):
    if not entry.isdigit() or int(entry) == my_pid:
        continue
    try:
        cwd = os.path.realpath(f"/proc/{entry}/cwd")
        if cwd != target and not cwd.startswith(target + "/"):
            continue
        cmdline = open(f"/proc/{entry}/cmdline", "rb").read().decode("utf-8", "ignore").split("\0")
        exe = os.path.basename(cmdline[0]) if cmdline and cmdline[0] else ""
        joined = " ".join(cmdline)
        if exe in ("tofu", "terraform", "ansible-playbook") or "ansible-playbook" in joined:
            sys.stderr.write(f"Active process PID {entry} ({exe}) is currently running in {target}\n")
            sys.exit(1)
    except OSError:
        continue
PY
            log_error "Wait for the active deployment operation to complete before updating."
            exit 1
        fi
    fi
}

# Creates a private timestamped backup of OpenTofu state files before any in-place update.
backup_existing_tfstate() {
    local dir="$1"
    [[ -d "$dir" ]] || return 0

    local -a state_items=()
    [[ -f "$dir/terraform.tfstate" ]] && state_items+=("terraform.tfstate")
    [[ -f "$dir/terraform.tfstate.backup" ]] && state_items+=("terraform.tfstate.backup")
    [[ -f "$dir/.terraform.lock.hcl" ]] && state_items+=(".terraform.lock.hcl")
    if [[ -d "$dir/terraform.tfstate.d" ]] && [[ -n "$(ls -A "$dir/terraform.tfstate.d" 2>/dev/null || true)" ]]; then
        state_items+=("terraform.tfstate.d")
    fi
    (( ${#state_items[@]} > 0 )) || return 0

    local backup_dir="${LAB_STATE_BACKUP_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/backups}"
    local stamp="" archive=""
    stamp="$(date -u +%Y%m%dT%H%M%SZ)"
    umask 077
    mkdir -p "$backup_dir"
    chmod 700 "$backup_dir"
    archive="${backup_dir}/tfstate-${stamp}-$$.tar.gz"
    COPYFILE_DISABLE=1 tar -czf "$archive" -C "$dir" "${state_items[@]}"
    chmod 600 "$archive"
    log_info "Backed up OpenTofu state to ${archive}"

    # Retain the 10 most recent state backups.
    local -a old_backups=()
    mapfile -t old_backups < <(ls -1t "${backup_dir}"/tfstate-*.tar.gz 2>/dev/null | tail -n +11 || true)
    if (( ${#old_backups[@]} > 0 )); then
        rm -f -- "${old_backups[@]}"
    fi
}

# Copies only code/documentation files from SRC into DEST, never touching state, inventories, or output/.
overlay_project_files() {
    local src="$1" dst="$2" item=""
    local -a code_items=(
        orchestrate.sh
        prep_host.sh
        install.sh
        versions.env
        main.tf
        .terraform.lock.hcl
        .gitignore
        README.md
        CHANGELOG.md
        playbooks
        scripts
        tests
        docs
    )

    for req in orchestrate.sh prep_host.sh versions.env main.tf; do
        if [[ ! -f "${src}/${req}" ]]; then
            log_error "Source bundle at ${src} is missing required file '${req}'."
            exit 1
        fi
    done

    mkdir -p "$dst"
    local -a present_items=()
    for item in "${code_items[@]}"; do
        [[ -e "${src}/${item}" ]] && present_items+=("$item")
    done

    COPYFILE_DISABLE=1 tar -cf - -C "$src" "${present_items[@]}" | tar -xf - -C "$dst"
    chmod 0755 "$dst/orchestrate.sh" "$dst/prep_host.sh"
    [[ -f "$dst/install.sh" ]] && chmod 0755 "$dst/install.sh"
    chmod 0755 "$dst"/scripts/*.sh "$dst"/tests/test_*.sh 2>/dev/null || true
}

download_github_tarball() {
    local ref="$1" dest_extract="$2"
    local tmp_tar="" url="" extracted_root=""
    tmp_tar="$(mktemp)"
    local -a candidate_urls=(
        "https://codeload.github.com/${REPO_SLUG}/tar.gz/refs/tags/${ref}"
        "https://codeload.github.com/${REPO_SLUG}/tar.gz/refs/heads/${ref}"
        "https://codeload.github.com/${REPO_SLUG}/tar.gz/${ref}"
    )

    local ok=0
    for url in "${candidate_urls[@]}"; do
        if curl -fsSL --connect-timeout 10 --max-time 60 "$url" -o "$tmp_tar" 2>/dev/null; then
            if tar -tzf "$tmp_tar" >/dev/null 2>&1; then
                ok=1
                break
            fi
        fi
    done

    if (( ok == 0 )); then
        rm -f -- "$tmp_tar"
        log_error "Could not download '${ref}' from https://github.com/${REPO_SLUG}."
        exit 1
    fi

    tar -xzf "$tmp_tar" -C "$dest_extract"
    rm -f -- "$tmp_tar"
    extracted_root="$(find "$dest_extract" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
    if [[ -z "$extracted_root" ]]; then
        log_error "Downloaded archive for '${ref}' was empty."
        exit 1
    fi
    printf '%s\n' "$extracted_root"
}

sync_code_into_install_dir() {
    local is_existing=0
    [[ -f "$INSTALL_DIR/orchestrate.sh" ]] && is_existing=1

    if (( is_existing == 1 )); then
        check_no_active_operations "$INSTALL_DIR"
        backup_existing_tfstate "$INSTALL_DIR"
    fi

    if [[ -n "$SOURCE_DIR" ]]; then
        [[ -d "$SOURCE_DIR" ]] || { log_error "Source directory does not exist: ${SOURCE_DIR}"; exit 1; }
        local src_abs="" dst_abs=""
        src_abs="$(cd "$SOURCE_DIR" && pwd)"
        mkdir -p "$INSTALL_DIR"
        dst_abs="$(cd "$INSTALL_DIR" && pwd)"
        if [[ "$src_abs" != "$dst_abs" ]]; then
            overlay_project_files "$src_abs" "$dst_abs"
        fi
        local ver_label="${TARGET_REF:-local-source}"
        if [[ -d "${src_abs}/.git" ]] && command -v git >/dev/null 2>&1; then
            ver_label="$(git -C "$src_abs" describe --tags --always 2>/dev/null || echo "$ver_label")"
        fi
        printf '%s\n' "$ver_label" > "${dst_abs}/.lab-automation-version"
        return 0
    fi

    # Resolve target ref: preserve current Git branch on update when --ref was not specified.
    if [[ -z "$TARGET_REF" ]]; then
        if [[ -d "$INSTALL_DIR/.git" ]] && command -v git >/dev/null 2>&1; then
            TARGET_REF="$(git -C "$INSTALL_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
        fi
        [[ -n "$TARGET_REF" ]] || TARGET_REF="main"
    fi

    if [[ -d "$INSTALL_DIR/.git" ]] && command -v git >/dev/null 2>&1; then
        local dirty=""
        dirty="$(git -C "$INSTALL_DIR" status --porcelain --untracked-files=no 2>/dev/null || true)"
        if [[ -n "$dirty" && "$FORCE_UPDATE" != "1" ]]; then
            log_error "Local modifications detected in tracked files under ${INSTALL_DIR}:"
            printf '%s\n' "$dirty" >&2
            log_error "Commit/stash your changes or re-run with --force (state and ./output/ are always preserved)."
            exit 1
        fi
        log_info "Fetching '${TARGET_REF}' from https://github.com/${REPO_SLUG}..."
        git -C "$INSTALL_DIR" fetch --tags --prune origin
        if (( FORCE_UPDATE == 1 )) && [[ -n "$dirty" ]]; then
            git -C "$INSTALL_DIR" checkout -- .
        fi
        if git -C "$INSTALL_DIR" show-ref --verify --quiet "refs/tags/${TARGET_REF}"; then
            git -C "$INSTALL_DIR" checkout -q "refs/tags/${TARGET_REF}"
        elif git -C "$INSTALL_DIR" show-ref --verify --quiet "refs/remotes/origin/${TARGET_REF}"; then
            git -C "$INSTALL_DIR" checkout -B "$TARGET_REF" "origin/${TARGET_REF}"
        else
            git -C "$INSTALL_DIR" checkout "$TARGET_REF"
        fi
        chmod 0755 "$INSTALL_DIR/orchestrate.sh" "$INSTALL_DIR/prep_host.sh"
        [[ -f "$INSTALL_DIR/install.sh" ]] && chmod 0755 "$INSTALL_DIR/install.sh"
        chmod 0755 "$INSTALL_DIR"/scripts/*.sh "$INSTALL_DIR"/tests/test_*.sh 2>/dev/null || true
        git -C "$INSTALL_DIR" describe --tags --always > "$INSTALL_DIR/.lab-automation-version" 2>/dev/null || \
            printf '%s\n' "$TARGET_REF" > "$INSTALL_DIR/.lab-automation-version"
        return 0
    fi

    if (( is_existing == 0 )) && [[ ! -d "$INSTALL_DIR" || -z "$(ls -A "$INSTALL_DIR" 2>/dev/null || true)" ]] && command -v git >/dev/null 2>&1; then
        log_info "Cloning https://github.com/${REPO_SLUG} (${TARGET_REF}) into ${INSTALL_DIR}..."
        git clone --branch "$TARGET_REF" "https://github.com/${REPO_SLUG}.git" "$INSTALL_DIR"
        chmod 0755 "$INSTALL_DIR/orchestrate.sh" "$INSTALL_DIR/prep_host.sh"
        [[ -f "$INSTALL_DIR/install.sh" ]] && chmod 0755 "$INSTALL_DIR/install.sh"
        chmod 0755 "$INSTALL_DIR"/scripts/*.sh "$INSTALL_DIR"/tests/test_*.sh 2>/dev/null || true
        git -C "$INSTALL_DIR" describe --tags --always > "$INSTALL_DIR/.lab-automation-version" 2>/dev/null || \
            printf '%s\n' "$TARGET_REF" > "$INSTALL_DIR/.lab-automation-version"
        return 0
    fi

    # Tarball install/update fallback (works even without git installed, or on non-git directories).
    if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
        log_error "Both 'curl' and 'tar' are required when 'git' is unavailable."
        exit 1
    fi
    log_info "Downloading '${TARGET_REF}' archive from https://github.com/${REPO_SLUG}..."
    local tmp_extract="" extracted=""
    tmp_extract="$(mktemp -d)"
    extracted="$(download_github_tarball "$TARGET_REF" "$tmp_extract")"
    overlay_project_files "$extracted" "$INSTALL_DIR"
    rm -rf -- "$tmp_extract"
    printf '%s\n' "$TARGET_REF" > "$INSTALL_DIR/.lab-automation-version"
}

host_needs_prep() {
    local tool="" ruser=""
    export PATH="/snap/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
    for tool in lxc tofu ansible-playbook python3 curl jq; do
        command -v "$tool" >/dev/null 2>&1 || return 0
    done
    [[ -s "${HOME}/.ssh/id_rsa_lab" && -s "${HOME}/.ssh/id_rsa_lab.pub" ]] || return 0
    ruser="$(id -un)"
    if lxc storage list --format csv >/dev/null 2>&1; then
        return 1
    elif getent group lxd 2>/dev/null | grep -Eq "(^|:|,)${ruser}(,|$)" && sg lxd -c "lxc storage list --format csv" >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

install_cli_launcher() {
    (( INSTALL_LAUNCHER == 1 )) || return 0

    local abs_install="" target_bin="" launcher_path="" tmp_launcher=""
    abs_install="$(cd "$INSTALL_DIR" && pwd)"

    if [[ -n "$BIN_DIR" ]]; then
        target_bin="$BIN_DIR"
    elif (( USER_BIN == 1 )); then
        target_bin="${HOME}/.local/bin"
    else
        target_bin="/usr/local/bin"
    fi
    launcher_path="${target_bin}/lab-automation"

    tmp_launcher="$(mktemp)"
    cat > "$tmp_launcher" <<EOF
#!/usr/bin/env bash
# Global launcher for Canonical Lab Automation
set -euo pipefail
INSTALL_DIR=$(printf '%q' "$abs_install")
export LAB_CALLER_PWD="\${LAB_CALLER_PWD:-\$PWD}"
cd "\$INSTALL_DIR"
export LAB_CLI_NAME="lab-automation"
export PATH="/snap/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:\${PATH:-}"
if [[ " \$(id -nG) " != *" lxd "* ]] && getent group lxd 2>/dev/null | grep -Eq "(^|:|,)\$(id -un)(,|\$)"; then
    cmd=""
    for arg in "\$INSTALL_DIR/orchestrate.sh" "\$@"; do
        printf -v q '%q' "\$arg"
        cmd+="\${q} "
    done
    exec sg lxd -c "\$cmd"
fi
exec "\$INSTALL_DIR/orchestrate.sh" "\$@"
EOF
    chmod 0755 "$tmp_launcher"

    if [[ "$target_bin" == "/usr/local/bin" && ! -w "$target_bin" ]]; then
        if sudo -n true 2>/dev/null; then
            sudo install -d -m 0755 "$target_bin"
            sudo install -m 0755 "$tmp_launcher" "$launcher_path"
        elif (: </dev/tty) 2>/dev/null; then
            sudo install -d -m 0755 "$target_bin" </dev/tty
            sudo install -m 0755 "$tmp_launcher" "$launcher_path" </dev/tty
        else
            target_bin="${HOME}/.local/bin"
            launcher_path="${target_bin}/lab-automation"
            mkdir -p "$target_bin"
            install -m 0755 "$tmp_launcher" "$launcher_path"
        fi
    else
        mkdir -p "$target_bin"
        install -m 0755 "$tmp_launcher" "$launcher_path"
    fi
    rm -f -- "$tmp_launcher"
    INSTALLED_LAUNCHER_PATH="$launcher_path"
}

run_uninstall() {
    local target_bin="${BIN_DIR:-}" candidate=""
    local -a candidates=()
    if [[ -n "$target_bin" ]]; then
        candidates=("${target_bin}/lab-automation")
    else
        candidates=("/usr/local/bin/lab-automation" "${HOME}/.local/bin/lab-automation")
    fi
    local removed=0
    for candidate in "${candidates[@]}"; do
        [[ -f "$candidate" ]] || continue
        if [[ -w "$(dirname "$candidate")" ]]; then
            rm -f -- "$candidate"
            removed=1
            log_info "Removed launcher ${candidate}"
        else
            sudo rm -f -- "$candidate"
            removed=1
            log_info "Removed launcher ${candidate}"
        fi
    done

    if [[ -d "$INSTALL_DIR" ]]; then
        if [[ -d "$INSTALL_DIR/terraform.tfstate.d" && -n "$(ls -A "$INSTALL_DIR/terraform.tfstate.d" 2>/dev/null || true)" ]] \
            || [[ -f "$INSTALL_DIR/terraform.tfstate" ]]; then
            log_warn "Preserved ${INSTALL_DIR} because OpenTofu workspace state exists (destroy active environments first if you want to delete ${INSTALL_DIR})."
        else
            log_info "Installation directory ${INSTALL_DIR} kept (remove manually with 'rm -rf ${INSTALL_DIR}' if no longer needed)."
        fi
    fi
    (( removed == 1 )) && log_success "Uninstalled 'lab-automation' CLI launcher." || log_info "No 'lab-automation' CLI launcher found."
}

main_installer() {
    parse_installer_args "$@"
    check_non_root

    if (( UNINSTALL == 1 )); then
        run_uninstall
        return 0
    fi

    local was_installed=0
    [[ -f "$INSTALL_DIR/orchestrate.sh" ]] && was_installed=1

    sync_code_into_install_dir

    INSTALLED_LAUNCHER_PATH=""
    install_cli_launcher

    local run_prep=0
    case "$PREP_MODE" in
        always) run_prep=1 ;;
        never)  run_prep=0 ;;
        auto)
            if (( was_installed == 0 )) || host_needs_prep; then
                run_prep=1
            fi
            ;;
    esac

    if (( run_prep == 1 )); then
        log_info "Running host preparation (${INSTALL_DIR}/prep_host.sh)..."
        if [[ ! -t 0 ]] && (: </dev/tty) 2>/dev/null; then
            (cd "$INSTALL_DIR" && ./prep_host.sh </dev/tty)
        else
            (cd "$INSTALL_DIR" && ./prep_host.sh)
        fi
    else
        export PATH="/snap/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
        if command -v tofu >/dev/null 2>&1 && [[ -d "$INSTALL_DIR/.terraform" ]]; then
            (cd "$INSTALL_DIR" && tofu init -input=false >/dev/null) || \
                log_warn "OpenTofu provider init skipped; it will run on the next deployment."
        fi
    fi

    local ver="unknown"
    if [[ -f "$INSTALL_DIR/.lab-automation-version" ]]; then
        ver="$(<"$INSTALL_DIR/.lab-automation-version")"
    elif [[ -d "$INSTALL_DIR/.git" ]] && command -v git >/dev/null 2>&1; then
        ver="$(git -C "$INSTALL_DIR" describe --tags --always 2>/dev/null || echo "unknown")"
    fi

    if (( was_installed == 1 )); then
        log_success "Canonical Lab Automation updated in place (${ver}) — existing labs, state, and ./output/ preserved."
    else
        log_success "Canonical Lab Automation installed (${ver}) in ${INSTALL_DIR}."
    fi
    if [[ -n "$INSTALLED_LAUNCHER_PATH" ]]; then
        log_info "CLI command ready: ${INSTALLED_LAUNCHER_PATH} (run 'lab-automation' or 'lab-automation --help')"
        if [[ "$INSTALLED_LAUNCHER_PATH" == "${HOME}/.local/bin/"* && ":$PATH:" != *":${HOME}/.local/bin:"* ]]; then
            log_warn "Add ~/.local/bin to your PATH: export PATH=\"\$HOME/.local/bin:\$PATH\""
        fi
    fi
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
    main_installer "$@"
fi
