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

mode=${1:---installed}
[[ $mode == --installed || $mode == --runtime || $mode == --selected ]] ||
    eac3_die 'usage: verify-7.1.sh [--installed|--runtime|--selected]'

eac3_assert_test_overrides_safe
eac371_init_paths
eac3_require_not_quarantined "$EAC371_TARGET_HOME"
eac371_lock_both
eac371_require_no_journal
eac371_require_legacy_install 1
legacy_profile_path=$PROFILE_PATH
legacy_profile_id=$PROFILE_ID
eac371_load_active_state
eac371_verify_active_files

grep -Fxq ".include $legacy_profile_path" "$PROFILE_PATH" ||
    eac3_die 'combined DD+ 7.1 profile no longer includes the exact legacy profile'
grep -Fq "[Profile $EAC371_PROFILE_ID]" "$PROFILE_PATH" ||
    eac3_die 'combined profile is missing the exact DD+ 7.1 profile ID'
grep -Fq "node.name = \"$EAC371_SINK_NAME\"" "$WIREPLUMBER_CONFIG" ||
    eac3_die 'WirePlumber rule is missing the exact DD+ 7.1 sink'
if grep -R -E \
    'SPA_PLUGIN_DIR|ALSA_CONFIG_PATH|LD_LIBRARY_PATH|LD_PRELOAD|LD_AUDIT|/usr/local/share/alsa-card-profile' \
    "$ASOUNDRC" "$WIREPLUMBER_CONFIG" "$PROFILE_PATH"; then
    eac3_die 'forbidden global path substitution found in DD+ 7.1 integration'
fi

if [[ $mode == --runtime || $mode == --selected ]]; then
    eac3_check_compatibility yes ||
        eac3_die 'pinned SteamOS/HDMI compatibility gate failed'
    eac371_require_live_eld
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        command -v pactl >/dev/null 2>&1 || eac3_die 'pactl is required for runtime verification'
        for unit in pipewire.service wireplumber.service pipewire-pulse.service; do
            systemctl --user is-active --quiet "$unit" ||
                eac3_die "$unit is not active"
        done
        aplay -L >/dev/null 2>&1 ||
            eac3_die 'ALSA configuration does not parse with DD+ 7.1 active'
    fi
    cards=$(eac371_runtime_cards)
    eac371_cards_have_available_profile "$cards" "$legacy_profile_id" \
        "$EAC3_PROFILE_LABEL" 800 ||
        eac3_die 'verified legacy DD+ 5.1 profile is not available at priority 800'
    eac371_cards_have_available_profile "$cards" "$EAC371_PROFILE_ID" \
        "$EAC371_PROFILE_LABEL" 800 ||
        eac3_die 'exact DD+ 7.1 profile is not available at priority 800'
    [[ $(eac371_runtime_profile_set) == "$PROFILE_PATH" ]] ||
        eac3_die 'runtime card is not using the combined DD+ profile set'
fi

if [[ $mode == --selected ]]; then
    [[ $(eac371_runtime_active_profile) == "$EAC371_PROFILE_ID" ]] ||
        eac3_die 'DD+ 7.1 profile is not active'
    eac371_runtime_sink_exists "$EAC371_SINK_NAME" ||
        eac3_die 'DD+ 7.1 profile is active without its exact sink'
    [[ $(eac371_runtime_default_sink) == "$EAC371_SINK_NAME" ]] ||
        eac3_die 'DD+ 7.1 sink is not the default output'
    eac371_verify_selected_runtime_details ||
        eac3_die 'DD+ 7.1 sink format, channel map, or loaded private runtime is incorrect'
fi

eac3_note "DD+ 7.1 verification passed ($mode)"
