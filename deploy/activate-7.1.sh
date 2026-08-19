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

reload_audio=0
while (($#)); do
    case $1 in
        --reload-audio-stack) reload_audio=1 ;;
        -h|--help)
            printf '%s\n' 'usage: activate-7.1.sh [--reload-audio-stack]'
            exit 0
            ;;
        *) eac3_die "unknown DD+ 7.1 activation option: $1" ;;
    esac
    shift
done

eac3_assert_test_overrides_safe
eac371_init_paths
eac3_require_not_quarantined "$EAC371_TARGET_HOME"
eac371_lock_both
eac371_require_no_journal
[[ ! -e $EAC371_STATE && ! -L $EAC371_STATE ]] ||
    eac3_die 'DD+ 7.1 already has active integration state'
eac371_require_legacy_install
eac3_check_compatibility yes ||
    eac3_die 'pinned SteamOS/HDMI compatibility gate failed before DD+ 7.1 activation'
eac371_require_live_eld
eac371_verify_candidate
eac371_audit_candidate_runtime
eac371_preflight_absent_block

timestamp=$(date -u +%Y%m%dT%H%M%SZ)-$$
activation_dir="$EAC371_STATE_DIR/activations/$timestamp"
[[ ! -e $activation_dir && ! -L $activation_dir ]] ||
    eac3_die 'timestamped DD+ 7.1 activation directory already exists'
mkdir -p "$activation_dir"

rendered_profile="$activation_dir/hdmi-eac3-71.conf"
rendered_block="$activation_dir/asoundrc.7.1.block"
rendered_block_raw="$activation_dir/asoundrc.7.1.block.template"
rendered_wp="$activation_dir/99-steamos-eac3.conf"
asound_active="$activation_dir/asoundrc.active"
asound_backup="$activation_dir/asoundrc.before"
wp_backup="$activation_dir/99-steamos-eac3.conf.before"
failure_state="$activation_dir/failure.env"

eac3_replace_token '@EAC3_51_PROFILE_SET_PATH@' "$PROFILE_PATH" \
    "$EAC371_PROFILE_TEMPLATE" "$rendered_profile"
eac3_replace_token '@PLUGIN_PATH@' "$EAC371_PLUGIN_PATH" \
    "$EAC371_ALSA_TEMPLATE" "$rendered_block_raw"
eac371_extract_block "$rendered_block_raw" "$rendered_block" ||
    eac3_die 'candidate DD+ 7.1 ALSA template has malformed markers'
rm -f "$rendered_block_raw"
eac3_replace_token '@PROFILE_SET_PATH@' "$rendered_profile" \
    "$EAC371_WP_TEMPLATE" "$rendered_wp"

grep -Fxq ".include $PROFILE_PATH" "$rendered_profile" ||
    eac3_die 'combined profile does not include the exact legacy profile path'
[[ $(eac371_marker_count "$EAC371_MANAGED_BEGIN" "$rendered_block") -eq 1 &&
   $(eac371_marker_count "$EAC371_MANAGED_END" "$rendered_block") -eq 1 ]] ||
    eac3_die 'rendered DD+ 7.1 ALSA block has malformed markers'
grep -Fq "device.profile-set = \"$rendered_profile\"" "$rendered_wp" ||
    eac3_die 'rendered WirePlumber rule does not use the combined profile'

asound_before_sha=$(eac3_sha256 "$ASOUNDRC")
wp_before_sha=$(eac3_sha256 "$WIREPLUMBER_CONFIG")
[[ $wp_before_sha == "$WIREPLUMBER_CONFIG_SHA256" ]] ||
    eac3_die 'legacy WirePlumber file changed before activation'
legacy_runtime_profile_path=$(awk -F'"' \
    '/device.profile-set = / { print $2; exit }' "$WIREPLUMBER_CONFIG")
[[ $legacy_runtime_profile_path == /* ]] ||
    eac3_die 'legacy WirePlumber rule has no absolute profile-set path'
cp "$ASOUNDRC" "$asound_backup"
cp "$WIREPLUMBER_CONFIG" "$wp_backup"
chmod 0600 "$asound_backup" "$wp_backup"

cp "$ASOUNDRC" "$asound_active"
if [[ -s $ASOUNDRC && $(tail -c 1 "$ASOUNDRC" | wc -l | tr -d ' ') == 0 ]]; then
    printf '\n' >>"$asound_active"
fi
command cat "$rendered_block" >>"$asound_active"
chmod 0644 "$asound_active" "$rendered_profile" "$rendered_block" "$rendered_wp"
asound_active_sha=$(eac3_sha256 "$asound_active")
wp_active_sha=$(eac3_sha256 "$rendered_wp")

previous_profile=NONE
previous_default=NONE
previous_profile_set=NONE
if [[ $reload_audio -eq 1 ]]; then
    previous_profile=$(eac371_runtime_active_profile)
    previous_default=$(eac371_runtime_default_sink)
    previous_profile_set=$(eac371_runtime_profile_set)
    [[ $previous_profile == "$EAC3_PROFILE_ID" ]] ||
        eac3_die 'reload activation requires the verified legacy DD+ 5.1 profile to be active'
    [[ $previous_default == "$EAC3_SINK_NAME" ]] ||
        eac3_die 'reload activation requires the verified legacy DD+ 5.1 sink to be default'
    [[ $previous_profile_set == "$legacy_runtime_profile_path" ]] ||
        eac3_die 'reload activation requires the exact legacy DD+ 5.1 profile set to be loaded'
fi

transaction_active=0
reload_attempted=0
rollback_activation() {
    local status=$?
    local recovery_ok=1 files_ok=1 runtime_ok=1
    trap - EXIT
    if [[ $transaction_active -eq 1 ]]; then
        if ! eac371_try_restore_journal_files; then
            recovery_ok=0
            files_ok=0
        fi
        if [[ -e $EAC371_STATE || -L $EAC371_STATE ]]; then
            if [[ -f $EAC371_STATE && ! -L $EAC371_STATE ]]; then
                rm -f "$EAC371_STATE"
            else
                eac3_note 'WARNING: activation state became a non-regular path; preserving recovery journal'
                recovery_ok=0
            fi
        fi
        if [[ $reload_attempted -eq 1 ]]; then
            if ! eac371_runtime_restart >/dev/null 2>&1 ||
               ! eac371_restore_runtime_choice \
                    "$RUNTIME_PROFILE" "$RUNTIME_DEFAULT" "$RUNTIME_SINK" \
                    "$RUNTIME_PROFILE_SET" \
                    >/dev/null 2>&1; then
                eac3_note 'WARNING: audio runtime restoration failed; recovery journal was preserved'
                recovery_ok=0
                runtime_ok=0
            fi
        fi
        {
            eac3_write_state_value FAILED_AT "$(date -u +%Y%m%dT%H%M%SZ)"
            eac3_write_state_value EXIT_STATUS "$status"
            eac3_write_state_value FILES_RESTORED "$files_ok"
            eac3_write_state_value RUNTIME_RESTORED "$runtime_ok"
        } >"$failure_state"
        chmod 0600 "$failure_state"
        if [[ $recovery_ok -eq 1 ]]; then
            eac371_clear_journal || recovery_ok=0
        fi
        if [[ $recovery_ok -ne 1 ]]; then
            eac3_note "WARNING: run $SCRIPT_DIR/recover-7.1.sh before another DD+ 7.1 transaction"
        fi
    fi
    exit "$status"
}
trap rollback_activation EXIT

journal_template=$(mktemp "$activation_dir/.transaction.XXXXXX")
{
    eac3_write_state_value JOURNAL_VERSION 1
    eac3_write_state_value TRANSACTION_TYPE activate
    eac3_write_state_value ACTIVATION_DIR "$activation_dir"
    eac3_write_state_value ASOUNDRC_DEST "$ASOUNDRC"
    eac3_write_state_value ASOUNDRC_ROLLBACK_SOURCE "$asound_backup"
    eac3_write_state_value ASOUNDRC_ROLLBACK_SHA256 "$asound_before_sha"
    eac3_write_state_value ASOUNDRC_TRANSACTION_SHA256 "$asound_active_sha"
    eac3_write_state_value WIREPLUMBER_DEST "$WIREPLUMBER_CONFIG"
    eac3_write_state_value WIREPLUMBER_ROLLBACK_SOURCE "$wp_backup"
    eac3_write_state_value WIREPLUMBER_ROLLBACK_SHA256 "$wp_before_sha"
    eac3_write_state_value WIREPLUMBER_TRANSACTION_SHA256 "$wp_active_sha"
    eac3_write_state_value RELOAD_REQUESTED "$reload_audio"
    eac3_write_state_value RUNTIME_PROFILE "$previous_profile"
    eac3_write_state_value RUNTIME_DEFAULT "$previous_default"
    eac3_write_state_value RUNTIME_PROFILE_SET "$previous_profile_set"
    if [[ $reload_audio -eq 1 ]]; then
        eac3_write_state_value RUNTIME_SINK "$EAC3_SINK_NAME"
    else
        eac3_write_state_value RUNTIME_SINK NONE
    fi
    eac3_write_state_value DEACTIVATED_STATE NONE
} >"$journal_template"
chmod 0600 "$journal_template"
eac371_publish_new_file "$journal_template" "$EAC371_JOURNAL" 0600
rm -f "$journal_template"
transaction_active=1
eac371_parse_journal "$EAC371_JOURNAL"

eac371_atomic_replace "$asound_active" "$ASOUNDRC" "$asound_before_sha"
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == crash-after-asoundrc ]]; then
    trap - EXIT
    exit 98
fi
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == after-asoundrc ]]; then
    eac3_die 'injected activation failure after ALSA write'
fi
eac371_atomic_replace "$rendered_wp" "$WIREPLUMBER_CONFIG" "$wp_before_sha"
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == crash-after-wireplumber ]]; then
    trap - EXIT
    exit 98
fi
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == after-wireplumber ]]; then
    eac3_die 'injected activation failure after WirePlumber write'
fi

state_temp="$activation_dir/active.env"
{
    eac3_write_state_value ACTIVATED_AT "$timestamp"
    eac3_write_state_value ACTIVATION_DIR "$activation_dir"
    eac3_write_state_value LEGACY_STATE_SHA256 "$EAC371_LEGACY_STATE_SHA256"
    eac3_write_state_value LEGACY_RUNTIME_PROFILE_PATH "$legacy_runtime_profile_path"
    eac3_write_state_value RELEASE_VERSION "$EAC371_RELEASE_VERSION"
    eac3_write_state_value RELEASE_DIR "$EAC371_RELEASE_DIR"
    eac3_write_state_value CANDIDATE_MANIFEST_SHA256 "$EAC371_MANIFEST_SHA256"
    eac3_write_state_value PLUGIN_PATH "$EAC371_PLUGIN_PATH"
    eac3_write_state_value PLUGIN_SHA256 "$(eac3_sha256 "$EAC371_PLUGIN_PATH")"
    eac3_write_state_value PROFILE_PATH "$rendered_profile"
    eac3_write_state_value PROFILE_SHA256 "$(eac3_sha256 "$rendered_profile")"
    eac3_write_state_value ALSA_BLOCK_PATH "$rendered_block"
    eac3_write_state_value ALSA_BLOCK_SHA256 "$(eac3_sha256 "$rendered_block")"
    eac3_write_state_value ASOUNDRC "$ASOUNDRC"
    eac3_write_state_value ASOUNDRC_BEFORE_SHA256 "$asound_before_sha"
    eac3_write_state_value ASOUNDRC_ACTIVE_SHA256 "$asound_active_sha"
    eac3_write_state_value ASOUNDRC_BACKUP "$asound_backup"
    eac3_write_state_value WIREPLUMBER_CONFIG "$WIREPLUMBER_CONFIG"
    eac3_write_state_value WIREPLUMBER_BEFORE_SHA256 "$wp_before_sha"
    eac3_write_state_value WIREPLUMBER_ACTIVE_SHA256 "$wp_active_sha"
    eac3_write_state_value WIREPLUMBER_BACKUP "$wp_backup"
    eac3_write_state_value PROFILE_ID "$EAC371_PROFILE_ID"
    eac3_write_state_value SINK_NAME "$EAC371_SINK_NAME"
    eac3_write_state_value RELOAD_PERFORMED "$reload_audio"
} >"$state_temp"
chmod 0600 "$state_temp"
eac371_publish_new_file "$state_temp" "$EAC371_STATE" 0600
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == crash-after-state ]]; then
    trap - EXIT
    exit 98
fi
if [[ ${EAC3_TEST_MODE:-0} == 1 && ${EAC3_71_TEST_FAIL_STEP:-} == after-state ]]; then
    eac3_die 'injected activation failure after active-state publication'
fi

if [[ $reload_audio -eq 1 ]]; then
    reload_attempted=1
    eac371_runtime_restart || eac3_die 'audio stack did not reload with DD+ 7.1 integration'
    [[ $(eac371_runtime_profile_set) == "$rendered_profile" ]] ||
        eac3_die 'audio stack did not load the combined DD+ profile set'
    eac371_restore_runtime_choice \
        "$previous_profile" "$previous_default" "$EAC3_SINK_NAME" \
        "$rendered_profile" ||
        eac3_die 'pre-reload DD+ 5.1 profile/default could not be restored'
fi

eac371_clear_journal || eac3_die 'could not commit DD+ 7.1 activation journal'
transaction_active=0
trap - EXIT
eac3_note 'activated DD+ 7.1 integration without changing the selected profile'
if [[ $reload_audio -eq 0 ]]; then
    eac3_note 'the audio stack was not restarted; DD+ 5.1 remains loaded until an explicit reload'
fi
