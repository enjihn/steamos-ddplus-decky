#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=compatibility.env
source "${EAC3_COMPAT_MANIFEST:-$SCRIPT_DIR/compatibility.env}"

reload_audio=0
purge=0
while [[ $# -gt 0 ]]; do
    case $1 in
        --reload-audio-stack)
            reload_audio=1
            ;;
        --reload-wireplumber)
            eac3_die '--reload-wireplumber is incomplete; use --reload-audio-stack'
            ;;
        --purge-release)
            purge=1
            ;;
        -h|--help)
            printf '%s\n' \
                'usage: rollback.sh [--reload-audio-stack] [--purge-release]' \
                '' \
                'Removes only checksummed user-local integration files. Versioned' \
                'artifacts remain recoverable unless --purge-release is explicit.'
            exit 0
            ;;
        *)
            eac3_die "unknown rollback option: $1"
            ;;
    esac
    shift
done

eac3_assert_test_overrides_safe
target_home=${EAC3_HOME:-$HOME}
eac3_validate_home "$target_home"
state_dir="${EAC3_STATE_DIR:-$target_home/.local/state/steamos-eac3}"
state_file="$state_dir/install.env"
[[ -r $state_file ]] || {
    eac3_note 'no installed steamos-eac3 state exists; nothing to roll back'
    exit 0
}

exec 9>"$state_dir/install.lock"
if command -v flock >/dev/null 2>&1; then
    flock -n 9 || eac3_die 'another install or rollback is running'
fi

# shellcheck disable=SC1090
source "$state_file"
required_state=(
    RELEASE_VERSION RELEASE_DIR CURRENT_LINK PLUGIN_PATH PLUGIN_SHA256 PROFILE_PATH PROFILE_SHA256
    ASOUNDRC ASOUNDRC_EXISTED_BEFORE ASOUNDRC_BLOCK_SHA256
    WIREPLUMBER_CONFIG WIREPLUMBER_CONFIG_SHA256 PROFILE_ID
)
for key in "${required_state[@]}"; do
    [[ -n ${!key:-} ]] || eac3_die "install state is missing $key"
done

eac3_validate_version "$RELEASE_VERSION"
expected_release_dir="$target_home/.local/share/steamos-eac3/releases/$RELEASE_VERSION"
[[ $RELEASE_DIR == "$expected_release_dir" ]] ||
    eac3_die 'state release path is outside the managed tree'
[[ $CURRENT_LINK == "$target_home/.local/share/steamos-eac3/current" ]] ||
    eac3_die 'state current link is outside the managed tree'
[[ $PLUGIN_PATH == "$RELEASE_DIR/lib/alsa-lib/libasound_module_pcm_eac3.so" ]] ||
    eac3_die 'state plugin path is outside the release'
[[ $PROFILE_PATH == "$RELEASE_DIR/share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf" ]] ||
    eac3_die 'state profile path is outside the release'
[[ $ASOUNDRC == "$target_home/.asoundrc" ]] ||
    eac3_die 'state .asoundrc path is unexpected'
[[ $WIREPLUMBER_CONFIG == "$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" ]] ||
    eac3_die 'state WirePlumber path is unexpected'
plugin_basename=${PLUGIN_PATH##*/}

[[ -f $PLUGIN_PATH && $(eac3_sha256 "$PLUGIN_PATH") == "$PLUGIN_SHA256" ]] ||
    eac3_die 'installed plugin changed; refusing rollback'
[[ -f $PROFILE_PATH && $(eac3_sha256 "$PROFILE_PATH") == "$PROFILE_SHA256" ]] ||
    eac3_die 'installed profile-set changed; refusing rollback'
if [[ -e $WIREPLUMBER_CONFIG ]]; then
    [[ -f $WIREPLUMBER_CONFIG &&
       $(eac3_sha256 "$WIREPLUMBER_CONFIG") == "$WIREPLUMBER_CONFIG_SHA256" ]] ||
        eac3_die 'WirePlumber integration changed; refusing rollback'
fi
[[ -L $CURRENT_LINK && $(readlink "$CURRENT_LINK") == "$RELEASE_DIR" ]] ||
    eac3_die 'current link changed; refusing rollback'

block=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-block.XXXXXX")
trap 'rm -f "$block"' EXIT
eac3_replace_token '@PLUGIN_PATH@' "$CURRENT_LINK/lib/alsa-lib/libasound_module_pcm_eac3.so" \
    "$SCRIPT_DIR/templates/asoundrc.block.in" "$block"
[[ $(eac3_sha256 "$block") == "$ASOUNDRC_BLOCK_SHA256" ]] ||
    eac3_die 'source template does not match the installed managed block'

current_profile=$(eac3_active_profile || true)
if [[ $current_profile == "$EAC3_PROFILE_ID" &&
      $reload_audio -ne 1 ]]; then
    eac3_die 'DD+ is active; rollback requires --reload-audio-stack'
fi

desired_profile=$current_profile
previous_default_sink=$(eac3_default_sink || true)
if [[ $reload_audio -eq 1 && $current_profile == "$EAC3_PROFILE_ID" ]]; then
    desired_profile=$EAC3_FALLBACK_PROFILE_ID
    pactl set-card-profile \
        "$TARGET_WIREPLUMBER_DEVICE_NAME" "$desired_profile"
    for _ in {1..50}; do
        if [[ $(eac3_active_profile) == "$desired_profile" ]] &&
           eac3_sink_exists "$EAC3_FALLBACK_SINK_NAME"; then
            break
        fi
        sleep 0.1
    done
    [[ $(eac3_active_profile) == "$desired_profile" ]] &&
        eac3_sink_exists "$EAC3_FALLBACK_SINK_NAME" ||
        eac3_die 'could not leave DD+ for stock AC-3 before rollback'
    pactl set-default-sink "$EAC3_FALLBACK_SINK_NAME"
fi

# All preflight checks have passed. Remove only project-owned/checksummed data.
rm -f "$WIREPLUMBER_CONFIG"
eac3_remove_managed_block "$block" "$ASOUNDRC" "$ASOUNDRC_EXISTED_BEFORE"
rm -f "$CURRENT_LINK"

if [[ $purge -eq 1 ]]; then
    rm -rf -- "$RELEASE_DIR"
fi

rollback_record="$state_dir/rollback-$(date -u +%Y%m%dT%H%M%SZ).env"
mv "$state_file" "$rollback_record"
eac3_note 'removed the user-local DD+ profile integration; stock files were untouched'

if [[ $reload_audio -eq 1 ]]; then
    [[ ${EAC3_TEST_MODE:-0} != 1 ]] || eac3_die 'service reload is disabled in test mode'
    eac3_restart_audio_stack
    cards=$(pactl list cards)
    if [[ $cards == *"$EAC3_PROFILE_ID:"* ]]; then
        eac3_die 'custom profile remains after rollback'
    fi
    [[ $cards == *"$EAC3_FALLBACK_PROFILE_ID:"* ]] ||
        eac3_die 'stock AC-3 profile did not return after rollback'
    [[ $cards == *'output:hdmi-surround71:'* ]] ||
        eac3_die 'stock 7.1 LPCM profile did not return after rollback'

    if [[ -n $desired_profile && $cards == *"$desired_profile:"* ]]; then
        pactl set-card-profile \
            "$TARGET_WIREPLUMBER_DEVICE_NAME" "$desired_profile"
        for _ in {1..50}; do
            [[ $(eac3_active_profile) == "$desired_profile" ]] && break
            sleep 0.1
        done
        [[ $(eac3_active_profile) == "$desired_profile" ]] ||
            eac3_die "could not restore stock profile after rollback: $desired_profile"
    fi

    if [[ $desired_profile == "$EAC3_FALLBACK_PROFILE_ID" ]]; then
        previous_default_sink=$EAC3_FALLBACK_SINK_NAME
    fi
    if [[ -n $previous_default_sink ]]; then
        for _ in {1..50}; do
            eac3_sink_exists "$previous_default_sink" && break
            sleep 0.1
        done
        eac3_sink_exists "$previous_default_sink" ||
            eac3_die "stock sink did not return after rollback: $previous_default_sink"
        pactl set-default-sink "$previous_default_sink"
    fi

    for unit in pipewire.service wireplumber.service pipewire-pulse.service; do
        pid=$(systemctl --user show "$unit" -p MainPID --value)
        if grep -Fq "$plugin_basename" "/proc/$pid/maps"; then
            eac3_die "$unit still maps the custom E-AC-3 module after rollback"
        fi
    done
else
    eac3_note 'the audio stack was not restarted; the already-loaded graph is unchanged'
fi
