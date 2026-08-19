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

[[ $# -eq 0 ]] || eac3_die 'usage: select-7.1-profile.sh'
eac3_assert_test_overrides_safe
eac371_init_paths
eac3_require_not_quarantined "$EAC371_TARGET_HOME"
eac371_lock_both
eac371_require_no_journal
eac371_require_legacy_install 1
eac371_load_active_state
eac371_verify_active_files
eac371_require_live_eld
eac3_check_compatibility yes ||
    eac3_die 'live ELD/ABI gate failed; DD+ 7.1 profile was not changed'

cards=$(eac371_runtime_cards)
eac371_cards_have_available_profile "$cards" "$EAC371_PROFILE_ID" \
    "$EAC371_PROFILE_LABEL" 800 ||
    eac3_die 'DD+ 7.1 profile is not available at its required priority in the running graph'
[[ $(eac371_runtime_profile_set) == "$PROFILE_PATH" ]] ||
    eac3_die 'running graph has not loaded the combined DD+ profile set'

previous_profile=$(eac371_runtime_active_profile)
previous_default=$(eac371_runtime_default_sink)
[[ -n $previous_profile ]] || eac3_die 'could not determine the current HDMI profile'

restore_previous=1
restore_selection() {
    local status=$?
    trap - EXIT
    if [[ $restore_previous -eq 1 ]]; then
        if ! eac371_restore_runtime_choice \
            "$previous_profile" "$previous_default" NONE "$PROFILE_PATH"; then
            eac3_note 'WARNING: automatic restoration of the previous profile/default failed'
        fi
    fi
    exit "$status"
}
trap restore_selection EXIT

eac371_runtime_set_profile "$EAC371_PROFILE_ID" ||
    eac3_die 'DD+ 7.1 profile selection request failed'
eac371_wait_profile "$EAC371_PROFILE_ID" "$EAC371_SINK_NAME" ||
    eac3_die 'DD+ 7.1 profile did not create its exact sink'
eac371_runtime_set_default "$EAC371_SINK_NAME" ||
    eac3_die 'DD+ 7.1 sink could not become the default output'
[[ $(eac371_runtime_active_profile) == "$EAC371_PROFILE_ID" &&
   $(eac371_runtime_default_sink) == "$EAC371_SINK_NAME" ]] ||
    eac3_die 'DD+ 7.1 selection did not reach its required final state'
eac371_verify_selected_runtime_details ||
    eac3_die 'DD+ 7.1 selected graph has the wrong format, channel map, or private runtime'

restore_previous=0
trap - EXIT
eac3_note "selected $EAC371_PROFILE_LABEL; no test audio was played"
