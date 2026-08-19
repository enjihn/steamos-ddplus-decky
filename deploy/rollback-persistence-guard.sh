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

restore=0
while (($#)); do
    case $1 in
        --restore-quarantine) restore=1 ;;
        -h|--help)
            printf 'usage: %s [--restore-quarantine]\n' "$0"
            exit 0
            ;;
        *) eac3_die "unknown persistence rollback option: $1" ;;
    esac
    shift
done

target_home=${EAC3_HOME:-${HOME:?HOME is not set}}
eac3_validate_home "$target_home"
[[ $target_home != / ]] || eac3_die 'refusing broad target home'
state_dir=${EAC3_STATE_DIR:-$target_home/.local/state/steamos-eac3}
install_state=$state_dir/persistence-install.env
libexec=$target_home/.local/libexec/steamos-eac3
unit_dir=$target_home/.config/systemd/user
dropin_dir=$unit_dir/wireplumber.service.d
quarantine=$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf.steamos-eac3-quarantined

eac3_persistence_init_paths
eac3_persistence_lock_nonblocking ||
    eac3_die 'persistence rollback is already running or an audio transaction is active'
[[ -e $install_state || -L $install_state ]] || {
    eac3_note 'persistence guard is not installed; nothing to remove'
    exit 0
}
[[ -f $install_state && ! -L $install_state ]] ||
    eac3_die 'persistence install state is not a regular file'

state_value() {
    local key=$1
    awk -F= -v key="$key" '$1 == key { count++; value=$2 } END { if (count != 1 || value == "") exit 1; print value }' \
        "$install_state"
}
[[ $(state_value VERSION) == 1 ]] || eac3_die 'persistence install state version mismatch'
declare -a expected_paths=(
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
for index in "${!expected_paths[@]}"; do
    printf -v key 'FILE_%02d' "$index"
    printf -v sha_key 'SHA256_%02d' "$index"
    path=$(state_value "$key") || eac3_die "install state lacks $key"
    expected_sha=$(state_value "$sha_key") || eac3_die "install state lacks $sha_key"
    [[ $path == "${expected_paths[index]}" && $expected_sha =~ ^[0-9a-f]{64}$ &&
       -f $path && ! -L $path && $(eac3_sha256 "$path") == "$expected_sha" ]] ||
        eac3_die "changed or unexpected installed guard file: $path"
done

# Restore through the trusted rollback process only after every installed
# component has been checksummed, and while the same transaction locks remain
# held for the subsequent removal. Never execute an installed guard that has
# not yet been authenticated.
if [[ $restore == 1 ]]; then
    eac3_persistence_restore_quarantine_locked ||
        eac3_die 'checksummed quarantine restoration failed'
fi

# Remove dependency edges before the executable they reference. This does not
# restart WirePlumber or alter any active audio graph.
rm -f "$dropin_dir/90-steamos-eac3-persistence.conf" \
    "$unit_dir/steamos-eac3-preflight.service" \
    "$unit_dir/steamos-eac3-poststart.service"
if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
    [[ -n ${EAC3_SYSTEMCTL_LOG:-} ]] && printf '%s\n' '--user daemon-reload' >>"$EAC3_SYSTEMCTL_LOG"
else
    systemctl --user daemon-reload
fi
rm -f \
    "$libexec/persistence-guard" \
    "$libexec/compatibility.env" \
    "$libexec/lib/common.sh" \
    "$libexec/lib/compat.sh" \
    "$libexec/lib/71-common.sh" \
    "$libexec/lib/persistence.sh" \
    "$install_state"
rmdir "$libexec/lib" "$libexec" "$dropin_dir" 2>/dev/null || true
if [[ -f $quarantine && ! -L $quarantine ]]; then
    eac3_note "preserved quarantined integration: $quarantine ($(eac3_sha256 "$quarantine"))"
fi
eac3_note 'removed only the persistence guard; audio services were not restarted'
