#!/bin/bash
# Tests for Menu 15 / ./orchestrate.sh --cache (APT cacher, LXD image warmup, and host snap cache).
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

# 1. pkg_cache_enable_apt launches lab-pkg-cache, pins IP, saves 0600 settings, and refuses unowned container.
(
    PKG_CACHE_STATE_DIR="$TMP/pkg-state"
    PKG_CACHE_SETTINGS="$PKG_CACHE_STATE_DIR/settings.env"
    LXD_NETWORK_NAME="lxdbr0"
    LXD_STORAGE_POOL="default"
    : > "$TMP/calls"
    ct_exists=0
    ct_owner="pkg-cache"

    pkg_cache_lxc() {
        echo "pkg_lxc $*" >> "$TMP/calls"
        case "$1 $2" in
            "info local:lab-pkg-cache")
                (( ct_exists == 1 )) && return 0 || return 1
                ;;
            "launch "*)
                ct_exists=1
                return 0
                ;;
            "config get")
                echo "$ct_owner"
                return 0
                ;;
            "list local:^lab-pkg-cache$")
                if [[ "$*" == *"--format json"* ]]; then
                    printf '[{"name":"lab-pkg-cache","state":{"network":{"eth0":{"addresses":[{"family":"inet","scope":"global","address":"10.99.0.250"}]}}}}]\n'
                else
                    echo "RUNNING"
                fi
                return 0
                ;;
            *) return 0 ;;
        esac
    }
    lxc() {
        echo "guest_lxc $*" >> "$TMP/calls"
        if [[ "$1" == "list" ]]; then
            echo "student01-training-microcloud-node-1,RUNNING"
        fi
        return 0
    }
    lab_overview_list_labs() {
        echo "student01 student01_training-microcloud microcloud training"
    }
    curl() {
        printf '200'
        return 0
    }

    pkg_cache_enable_apt >/dev/null
    [[ -f "$PKG_CACHE_SETTINGS" && "$(stat -c %a "$PKG_CACHE_SETTINGS")" == "600" ]] ||
        fail "PKG_CACHE_SETTINGS must be created with 0600 permissions"
    [[ "$(pkg_cache_saved_ip)" == "10.99.0.250" ]] || fail "Saved cache IP must be 10.99.0.250"
    calls="$(cat "$TMP/calls")"
    assert_contains "$calls" "launch ${PKG_CACHE_IMAGE} local:lab-pkg-cache --network lxdbr0 --storage default"
    assert_contains "$calls" "config device set local:lab-pkg-cache eth0 ipv4.address=10.99.0.250"
    assert_contains "$calls" "guest_lxc exec local:student01-training-microcloud-node-1 -- bash -s 10.99.0.250 3142"

    # Unowned container must be refused on rerun/destroy.
    ct_owner="someone-else"
    if pkg_cache_enable_apt >/dev/null 2>&1; then
        fail "Unowned lab-pkg-cache must be refused"
    fi
    if pkg_cache_destroy 0 >/dev/null 2>&1; then
        fail "Destroy must refuse unowned lab-pkg-cache"
    fi

    # Owned container destroy removes container, settings, and guest proxy files.
    ct_owner="pkg-cache"
    : > "$TMP/calls"
    pkg_cache_destroy 0 >/dev/null
    [[ ! -f "$PKG_CACHE_SETTINGS" ]] || fail "Destroy must remove settings.env"
    assert_contains "$(cat "$TMP/calls")" "delete --force local:lab-pkg-cache"
    assert_contains "$(cat "$TMP/calls")" "rm -f /etc/apt/apt.conf.d/01lab-cache /usr/local/bin/lab-apt-proxy-detect"
)

# 2. pkg_cache_warm_snaps downloads once, skips cached blobs on rerun, and pkg_cache_stage_snaps_to_lab installs missing snaps.
(
    PKG_CACHE_SNAP_DIR="$TMP/lab-automation/snaps"
    : > "$TMP/snap-calls"
    snap() {
        echo "snap $*" >> "$TMP/snap-calls"
        if [[ "$1" == "download" ]]; then
            local name="$2"
            touch "${name}_cached.snap" "${name}_cached.assert"
            return 0
        fi
        return 0
    }
    pkg_cache_warm_snaps >/dev/null
    first_downloads="$(grep -c '^snap download ' "$TMP/snap-calls")"
    (( first_downloads == 9 )) || fail "Expected 9 snaps downloaded on cold cache (including core26), got $first_downloads"

    # Second run must hit local cache with 0 new downloads.
    : > "$TMP/snap-calls"
    pkg_cache_warm_snaps >/dev/null
    [[ ! -s "$TMP/snap-calls" ]] || fail "Warm snap cache must not re-download existing blobs: $(cat "$TMP/snap-calls")"

    # Stage snaps to a multi-node full K8s Snap workspace: skips already-installed snapd/core24,
    # and stages k8s --classic onto EVERY running node even if `lxc exec` drains stdin.
    : > "$TMP/stage-calls"
    lxc() {
        echo "$*" >> "$TMP/stage-calls"
        if [[ "$1" == "list" ]]; then
            printf 'demo-k8s-snap-cp-1,RUNNING\ndemo-k8s-snap-worker-1,RUNNING\n'
            return 0
        fi
        # Simulate real `lxc exec` consuming any unredirected stdin.
        [[ "$1" == "exec" ]] && cat >/dev/null || true
        if [[ "$*" == *"-- snap list snapd"* || "$*" == *"-- snap list core24"* ]]; then
            return 0
        fi
        if [[ "$*" == *"-- snap list k8s"* ]]; then
            return 1
        fi
        return 0
    }
    pkg_cache_stage_snaps_to_lab "demo_k8s-snap" "k8s-snap" >/dev/null
    stage_calls="$(cat "$TMP/stage-calls")"
    assert_not_contains "$stage_calls" "snapd.snap"
    assert_contains "$stage_calls" "file push"
    assert_contains "$stage_calls" "local:demo-k8s-snap-cp-1/var/cache/lab-snaps/k8s.snap"
    assert_contains "$stage_calls" "local:demo-k8s-snap-worker-1/var/cache/lab-snaps/k8s.snap"

    # Purge ('1') removes PKG_CACHE_SNAP_DIR too.
    pkg_cache_lxc() { return 1; }
    lab_overview_list_labs() { :; }
    PKG_CACHE_SETTINGS="$TMP/no-settings.env"
    pkg_cache_destroy 1 >/dev/null
    [[ ! -d "$PKG_CACHE_SNAP_DIR" ]] || fail "Purge must remove PKG_CACHE_SNAP_DIR"
)

# 3. Automatic background cache preparation runs for batch/classroom/DR (training skips snap download; full warms scenario snaps).
(
    : > "$TMP/auto-calls"
    LXD_NETWORK_NAME="lxdbr0"
    LXD_STORAGE_POOL="default"
    pkg_cache_lxc() { return 0; }
    pkg_cache_warm_images() { echo "warm_images" >> "$TMP/auto-calls"; }
    pkg_cache_enable_apt() { echo "enable_apt" >> "$TMP/auto-calls"; }
    pkg_cache_warm_scenario_snaps() { echo "warm_snaps:$1" >> "$TMP/auto-calls"; }

    pkg_cache_auto_prepare_batch "training" "microcloud" >/dev/null
    [[ "$(cat "$TMP/auto-calls")" == $'warm_images\nenable_apt' ]] ||
        fail "Training batch auto-cache must warm images + APT only: $(cat "$TMP/auto-calls")"

    : > "$TMP/auto-calls"
    pkg_cache_auto_prepare_batch "full" "microcloud" >/dev/null
    [[ "$(cat "$TMP/auto-calls")" == $'warm_images\nenable_apt\nwarm_snaps:microcloud' ]] ||
        fail "Full batch auto-cache must also warm scenario snaps: $(cat "$TMP/auto-calls")"
)

echo "PASS: automatic background APT/Snap/image cache, Proxy-Auto-Detect guest wiring, and ownership safety"
