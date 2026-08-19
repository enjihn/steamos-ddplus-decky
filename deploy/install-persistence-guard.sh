#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=compatibility.env
source "${EAC3_COMPAT_MANIFEST:-$SCRIPT_DIR/compatibility.env}"
# shellcheck source=lib/compat.sh
source "$SCRIPT_DIR/lib/compat.sh"
# shellcheck source=lib/71-common.sh
source "$SCRIPT_DIR/lib/71-common.sh"
# shellcheck source=lib/persistence.sh
source "$SCRIPT_DIR/lib/persistence.sh"

[[ $# -eq 0 ]] || eac3_die 'usage: install-persistence-guard.sh'
eac3_assert_test_overrides_safe
eac3_persistence_init_paths
eac3_persistence_lock_nonblocking || eac3_die 'persistence installation is already running'
eac3_check_static_compatibility ||
    eac3_die 'static SteamOS compatibility gate failed; guard was not installed'
[[ ! -e $EAC3_PERSISTENCE_RECORD && ! -L $EAC3_PERSISTENCE_RECORD &&
   ! -e $EAC3_PERSISTENCE_QUARANTINE && ! -L $EAC3_PERSISTENCE_QUARANTINE ]] ||
    eac3_die 'integration is quarantined; resolve it before installing the guard'
eac3_persistence_owner_identity ||
    eac3_die 'could not prove ownership of the active WirePlumber integration'
[[ -f $EAC3_PERSISTENCE_SOURCE && ! -L $EAC3_PERSISTENCE_SOURCE &&
   $(eac3_sha256 "$EAC3_PERSISTENCE_SOURCE") == "$EAC3_PERSISTENCE_EXPECTED_SHA" ]] ||
    eac3_die 'active WirePlumber integration is not the checksummed owned file'

target_home=$EAC3_PERSISTENCE_HOME
libexec=$target_home/.local/libexec/steamos-eac3
unit_dir=$target_home/.config/systemd/user
dropin_dir=$unit_dir/wireplumber.service.d
install_state=$EAC3_PERSISTENCE_LEGACY_STATE_DIR/persistence-install.env

declare -a sources=(
    "$SCRIPT_DIR/persistence-guard.sh"
    "$SCRIPT_DIR/compatibility.env"
    "$SCRIPT_DIR/lib/common.sh"
    "$SCRIPT_DIR/lib/compat.sh"
    "$SCRIPT_DIR/lib/71-common.sh"
    "$SCRIPT_DIR/lib/persistence.sh"
    "$SCRIPT_DIR/templates/steamos-eac3-preflight.service"
    "$SCRIPT_DIR/templates/steamos-eac3-poststart.service"
    "$SCRIPT_DIR/templates/90-steamos-eac3-persistence.conf"
)
declare -a destinations=(
    "$libexec/persistence-guard"
    "$libexec/compatibility.env"
    "$libexec/lib/common.sh"
    "$libexec/lib/compat.sh"
    "$libexec/lib/71-common.sh"
    "$libexec/lib/persistence.sh"
    "$unit_dir/steamos-eac3-preflight.service"
    "$unit_dir/steamos-eac3-poststart.service"
    "$dropin_dir/90-steamos-eac3-persistence.conf"
)
declare -a modes=(0755 0644 0644 0644 0644 0644 0644 0644 0644)

install_exact() {
    local source=$1 destination=$2 mode=$3 directory temp source_sha
    directory=$(dirname "$destination")
    mkdir -p "$directory"
    [[ -d $directory && ! -L $directory ]] || eac3_die "unsafe guard directory: $directory"
    source_sha=$(eac3_sha256 "$source")
    if [[ -e $destination || -L $destination ]]; then
        [[ -f $destination && ! -L $destination &&
           $(eac3_sha256 "$destination") == "$source_sha" ]] ||
            eac3_die "refusing to overwrite changed guard file: $destination"
        chmod "$mode" "$destination"
        return
    fi
    temp=$(mktemp "$directory/.steamos-eac3-persistence.XXXXXX")
    cp "$source" "$temp"
    chmod "$mode" "$temp"
    mv "$temp" "$destination"
}

for index in "${!sources[@]}"; do
    [[ -f ${sources[index]} && ! -L ${sources[index]} ]] ||
        eac3_die "missing guard source file: ${sources[index]}"
    install_exact "${sources[index]}" "${destinations[index]}" "${modes[index]}"
done

installed_at=$(date -u +%Y%m%dT%H%M%SZ)-$$
if [[ -e $install_state || -L $install_state ]]; then
    [[ -f $install_state && ! -L $install_state ]] ||
        eac3_die 'persistence install state is not a regular file'
    installed_at=$(awk -F= '$1 == "INSTALLED_AT" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$install_state") || eac3_die 'persistence install state lacks a unique timestamp'
    [[ $installed_at =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+$ ]] ||
        eac3_die 'persistence install timestamp is malformed'
fi
state_temp=$(mktemp "$EAC3_PERSISTENCE_LEGACY_STATE_DIR/.persistence-install.XXXXXX")
{
    printf '%s\n' \
        'VERSION=1' \
        "INSTALLED_AT=$installed_at"
    for index in "${!destinations[@]}"; do
        printf 'FILE_%02d=%s\n' "$index" "${destinations[index]}"
        printf 'SHA256_%02d=%s\n' "$index" \
            "$(eac3_sha256 "${destinations[index]}")"
    done
} >"$state_temp"
chmod 0600 "$state_temp"
if [[ -e $install_state || -L $install_state ]]; then
    cmp "$state_temp" "$install_state" >/dev/null || {
        rm -f "$state_temp"
        eac3_die 'persistence install state already exists with different content'
    }
    rm -f "$state_temp"
else
    mv "$state_temp" "$install_state"
fi

if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
    [[ -n ${EAC3_SYSTEMCTL_LOG:-} ]] && printf '%s\n' '--user daemon-reload' >>"$EAC3_SYSTEMCTL_LOG"
else
    systemctl --user daemon-reload
fi
eac3_note 'installed fail-open persistence guard; audio services were not restarted'
