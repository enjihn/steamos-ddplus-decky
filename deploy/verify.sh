#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=compatibility.env
source "${EAC3_COMPAT_MANIFEST:-$SCRIPT_DIR/compatibility.env}"
# shellcheck source=lib/compat.sh
source "$SCRIPT_DIR/lib/compat.sh"

mode=${1:---installed}
[[ $mode == --installed || $mode == --runtime || $mode == --selected ]] ||
    eac3_die 'usage: verify.sh [--installed|--runtime|--selected]'

eac3_assert_test_overrides_safe
target_home=${EAC3_HOME:-$HOME}
eac3_validate_home "$target_home"
eac3_require_not_quarantined "$target_home"
state_dir="${EAC3_STATE_DIR:-$target_home/.local/state/steamos-eac3}"
state_file="$state_dir/install.env"
[[ -r $state_file ]] || eac3_die "missing install state: $state_file"
# shellcheck disable=SC1090
source "$state_file"

[[ -L $CURRENT_LINK && $(readlink "$CURRENT_LINK") == "$RELEASE_DIR" ]] ||
    eac3_die 'current release link is invalid'
[[ -f $PLUGIN_PATH && $(eac3_sha256 "$PLUGIN_PATH") == "$PLUGIN_SHA256" ]] ||
    eac3_die 'plugin checksum does not match install state'
[[ -f $PROFILE_PATH && $(eac3_sha256 "$PROFILE_PATH") == "$PROFILE_SHA256" ]] ||
    eac3_die 'profile-set checksum does not match install state'
[[ -f $WIREPLUMBER_CONFIG &&
   $(eac3_sha256 "$WIREPLUMBER_CONFIG") == "$WIREPLUMBER_CONFIG_SHA256" ]] ||
    eac3_die 'WirePlumber config checksum does not match install state'

block=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-verify.XXXXXX")
trap 'rm -f "$block"' EXIT
eac3_extract_managed_block "$ASOUNDRC" "$block" ||
    eac3_die 'managed ALSA block is absent or malformed'
[[ $(eac3_sha256 "$block") == "$ASOUNDRC_BLOCK_SHA256" ]] ||
    eac3_die 'managed ALSA block checksum does not match install state'

grep -Fq '.include /usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf' \
    "$PROFILE_PATH" || eac3_die 'custom profile no longer includes the stock /usr profile'
if grep -R -E 'SPA_PLUGIN_DIR|ALSA_CONFIG_PATH|LD_LIBRARY_PATH|/usr/local/share/alsa-card-profile' \
    "$ASOUNDRC" "$WIREPLUMBER_CONFIG" "$PROFILE_PATH"; then
    eac3_die 'forbidden global path substitution found'
fi

live_compatibility=no
[[ $mode == --installed ]] || live_compatibility=yes
eac3_check_compatibility "$live_compatibility" ||
    eac3_die 'target compatibility verification failed'

if [[ $mode == --runtime || $mode == --selected ]]; then
    command -v pactl >/dev/null 2>&1 || eac3_die 'pactl is required for runtime verification'
    for unit in pipewire.service wireplumber.service pipewire-pulse.service; do
        systemctl --user is-active --quiet "$unit" ||
            eac3_die "$unit is not active"
        pid=$(systemctl --user show "$unit" -p MainPID --value)
        [[ $pid =~ ^[1-9][0-9]*$ ]] ||
            eac3_die "$unit has no live main process"
    done
    cards=$(pactl list cards)
    [[ $cards == *"$EAC3_PROFILE_ID: $EAC3_PROFILE_LABEL"* ]] ||
        eac3_die 'exact DD+ profile label is not visible'
    profile_line=$(printf '%s\n' "$cards" | awk -v id="$EAC3_PROFILE_ID:" '
        $1 == id { print; exit }
    ')
    [[ $profile_line == *"priority: $EAC3_PROFILE_PRIORITY, available: yes"* ]] ||
        eac3_die 'DD+ profile is not a first-class available SteamOS choice'
    [[ $cards == *'output:hdmi-surround71:'* ]] ||
        eac3_die 'stock 7.1 LPCM profile is missing'
    [[ $cards == *'output:hdmi-ac3-surround:'* ]] ||
        eac3_die 'stock AC-3 profile is missing'
    [[ $cards == *"device.profile-set = \"$CURRENT_LINK/share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf\""* ]] ||
        eac3_die 'HDMI card is not using the versioned DD+ profile set'
    # The implementation PCM is intentionally hidden from ALSA name hints.
    # A successful enumeration proves the complete .asoundrc still parses;
    # the checksummed managed block above proves the private PCM definition.
    aplay -L >/dev/null 2>&1 ||
        eac3_die 'ALSA configuration does not parse after DD+ integration'
fi

if [[ $mode == --selected ]]; then
    [[ $(eac3_active_profile) == "$EAC3_PROFILE_ID" ]] ||
        eac3_die 'DD+ card profile is not active'
    eac3_sink_exists "$EAC3_SINK_NAME" ||
        eac3_die 'DD+ card profile is active but its sink was not created'
    [[ $(eac3_default_sink) == "$EAC3_SINK_NAME" ]] ||
        eac3_die 'DD+ sink is not the default output'
fi

eac3_note "verification passed ($mode)"
