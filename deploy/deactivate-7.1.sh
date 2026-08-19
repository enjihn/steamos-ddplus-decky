#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=compatibility.env
source "${EAC3_COMPAT_MANIFEST:-$SCRIPT_DIR/compatibility.env}"
# shellcheck source=lib/71-common.sh
source "$SCRIPT_DIR/lib/71-common.sh"

reload_audio=0
while (($#)); do
    case $1 in
        --reload-audio-stack) reload_audio=1 ;;
        -h|--help)
            printf '%s\n' 'usage: deactivate-7.1.sh [--reload-audio-stack]'
            exit 0
            ;;
        *) eac3_die "unknown DD+ 7.1 deactivation option: $1" ;;
    esac
    shift
done

eac3_assert_test_overrides_safe
eac371_init_paths
eac371_lock_both
eac371_require_no_journal
eac371_require_legacy_install 1
legacy_profile_id=$PROFILE_ID
legacy_profile_path=$PROFILE_PATH
legacy_wp_sha=$WIREPLUMBER_CONFIG_SHA256
eac371_load_active_state
eac371_verify_active_files

current_profile=$(eac371_runtime_active_profile)
current_default=$(eac371_runtime_default_sink)
[[ -n $current_profile ]] || eac3_die 'could not determine the current HDMI profile'
if [[ $current_profile == "$EAC371_PROFILE_ID" && $reload_audio -ne 1 ]]; then
    eac3_die 'DD+ 7.1 is active; deactivation requires --reload-audio-stack'
fi

desired_profile=$current_profile
desired_default=$current_default
if [[ $current_profile == "$EAC371_PROFILE_ID" ]]; then
    desired_profile=$legacy_profile_id
    if [[ $current_default == "$EAC371_SINK_NAME" ]]; then
        desired_default=$EAC3_SINK_NAME
    fi
fi

active_asound="$ACTIVATION_DIR/asoundrc.active"
active_wp="$ACTIVATION_DIR/99-steamos-eac3.conf"
[[ -f $active_asound && ! -L $active_asound &&
   $(eac3_sha256 "$active_asound") == "$ASOUNDRC_ACTIVE_SHA256" ]] ||
    eac3_die 'saved active ALSA transaction image changed'
[[ -f $active_wp && ! -L $active_wp &&
   $(eac3_sha256 "$active_wp") == "$WIREPLUMBER_ACTIVE_SHA256" ]] ||
    eac3_die 'saved active WirePlumber transaction image changed'

deactivated_at=$(date -u +%Y%m%dT%H%M%SZ)-$$
deactivated_state="$EAC371_STATE_DIR/deactivated-$deactivated_at.env"
transaction_active=0
runtime_mutated=0
rollback_deactivation() {
    local status=$?
    local recovery_ok=1
    trap - EXIT
    if [[ $transaction_active -eq 1 ]]; then
        eac371_try_restore_journal_files || recovery_ok=0
        if [[ ! -e $EAC371_STATE && ! -L $EAC371_STATE ]]; then
            if [[ -f $DEACTIVATED_STATE && ! -L $DEACTIVATED_STATE ]]; then
                mv "$DEACTIVATED_STATE" "$EAC371_STATE" || recovery_ok=0
            else
                eac3_note 'WARNING: active state could not be restored after deactivation failure'
                recovery_ok=0
            fi
        fi
        if [[ $runtime_mutated -eq 1 ]]; then
            if ! eac371_runtime_restart >/dev/null 2>&1 ||
               ! eac371_restore_runtime_choice \
                    "$RUNTIME_PROFILE" "$RUNTIME_DEFAULT" "$RUNTIME_SINK" \
                    "$RUNTIME_PROFILE_SET" \
                    >/dev/null 2>&1; then
                eac3_note 'WARNING: pre-deactivation runtime could not be restored; journal preserved'
                recovery_ok=0
            fi
        fi
        if [[ $recovery_ok -eq 1 ]]; then
            eac371_clear_journal || recovery_ok=0
        fi
        if [[ $recovery_ok -ne 1 ]]; then
            eac3_note "WARNING: run $SCRIPT_DIR/recover-7.1.sh before another DD+ 7.1 transaction"
        fi
    fi
    exit "$status"
}
trap rollback_deactivation EXIT

journal_template=$(mktemp "$ACTIVATION_DIR/.deactivation-transaction.XXXXXX")
{
    eac3_write_state_value JOURNAL_VERSION 1
    eac3_write_state_value TRANSACTION_TYPE deactivate
    eac3_write_state_value ACTIVATION_DIR "$ACTIVATION_DIR"
    eac3_write_state_value ASOUNDRC_DEST "$ASOUNDRC"
    eac3_write_state_value ASOUNDRC_ROLLBACK_SOURCE "$active_asound"
    eac3_write_state_value ASOUNDRC_ROLLBACK_SHA256 "$ASOUNDRC_ACTIVE_SHA256"
    eac3_write_state_value ASOUNDRC_TRANSACTION_SHA256 "$ASOUNDRC_BEFORE_SHA256"
    eac3_write_state_value WIREPLUMBER_DEST "$WIREPLUMBER_CONFIG"
    eac3_write_state_value WIREPLUMBER_ROLLBACK_SOURCE "$active_wp"
    eac3_write_state_value WIREPLUMBER_ROLLBACK_SHA256 "$WIREPLUMBER_ACTIVE_SHA256"
    eac3_write_state_value WIREPLUMBER_TRANSACTION_SHA256 "$WIREPLUMBER_BEFORE_SHA256"
    eac3_write_state_value RELOAD_REQUESTED "$reload_audio"
    eac3_write_state_value RUNTIME_PROFILE "$current_profile"
    if [[ -n $current_default ]]; then
        eac3_write_state_value RUNTIME_DEFAULT "$current_default"
    else
        eac3_write_state_value RUNTIME_DEFAULT NONE
    fi
    if [[ $current_profile == "$EAC371_PROFILE_ID" ]]; then
        eac3_write_state_value RUNTIME_SINK "$EAC371_SINK_NAME"
    else
        eac3_write_state_value RUNTIME_SINK NONE
    fi
    if [[ $reload_audio -eq 1 ]]; then
        eac3_write_state_value RUNTIME_PROFILE_SET "$PROFILE_PATH"
    else
        eac3_write_state_value RUNTIME_PROFILE_SET NONE
    fi
    eac3_write_state_value DEACTIVATED_STATE "$deactivated_state"
} >"$journal_template"
chmod 0600 "$journal_template"
eac371_publish_new_file "$journal_template" "$EAC371_JOURNAL" 0600
rm -f "$journal_template"
transaction_active=1
eac371_parse_journal "$EAC371_JOURNAL"

if [[ $reload_audio -eq 1 && $current_profile == "$EAC371_PROFILE_ID" ]]; then
    runtime_mutated=1
    eac371_runtime_set_profile "$legacy_profile_id" ||
        eac3_die 'could not leave DD+ 7.1 before deactivation'
    eac371_wait_profile "$legacy_profile_id" "$EAC3_SINK_NAME" ||
        eac3_die 'legacy DD+ 5.1 sink did not return before deactivation'
    if [[ $current_default == "$EAC371_SINK_NAME" ]]; then
        eac371_runtime_set_default "$EAC3_SINK_NAME" ||
            eac3_die 'legacy DD+ 5.1 sink could not become default before deactivation'
    fi
fi

eac371_atomic_replace "$ASOUNDRC_BACKUP" "$ASOUNDRC" "$ASOUNDRC_ACTIVE_SHA256"
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == deactivate-crash-after-asoundrc ]]; then
    trap - EXIT
    exit 98
fi
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == deactivate-after-asoundrc ]]; then
    eac3_die 'injected deactivation failure after ALSA restore'
fi
eac371_atomic_replace \
    "$WIREPLUMBER_BACKUP" "$WIREPLUMBER_CONFIG" "$WIREPLUMBER_ACTIVE_SHA256"
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == deactivate-crash-after-wireplumber ]]; then
    trap - EXIT
    exit 98
fi
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == deactivate-after-wireplumber ]]; then
    eac3_die 'injected deactivation failure after WirePlumber restore'
fi

[[ $(eac3_sha256 "$ASOUNDRC") == "$ASOUNDRC_BEFORE_SHA256" ]] ||
    eac3_die 'legacy ALSA configuration was not restored exactly'
[[ $(eac3_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]] ||
    eac3_die 'legacy WirePlumber configuration was not restored exactly'
grep -Fxq '.include /usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf' \
    "$legacy_profile_path" || eac3_die 'legacy profile set changed during deactivation'

if [[ $reload_audio -eq 1 ]]; then
    runtime_mutated=1
    eac371_runtime_restart || eac3_die 'audio stack did not reload after DD+ 7.1 deactivation'
    [[ $(eac371_runtime_profile_set) == "$LEGACY_RUNTIME_PROFILE_PATH" ]] ||
        eac3_die 'audio stack did not return to the exact legacy profile set'
    eac371_restore_runtime_choice \
        "$desired_profile" "$desired_default" NONE \
        "$LEGACY_RUNTIME_PROFILE_PATH" ||
        eac3_die 'pre-deactivation profile/default could not be restored safely'
fi

mv "$EAC371_STATE" "$deactivated_state"
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == deactivate-crash-after-state-move ]]; then
    trap - EXIT
    exit 98
fi
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == deactivate-after-state-move ]]; then
    eac3_die 'injected deactivation failure after active-state move'
fi
eac371_clear_journal || eac3_die 'could not commit DD+ 7.1 deactivation journal'
transaction_active=0
trap - EXIT
eac3_note 'deactivated DD+ 7.1 and restored the exact legacy DD+ 5.1 files'
if [[ $reload_audio -eq 0 ]]; then
    eac3_note 'the audio stack was not restarted; its already-loaded graph is unchanged'
fi
