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

artifact=
version=
reload_audio=0

usage() {
    printf '%s\n' \
        'usage: install.sh --artifact PATH --version VERSION [--reload-audio-stack]' \
        '' \
        'Installs a user-local release. It does not restart audio services unless' \
        '--reload-audio-stack is explicitly supplied.'
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --artifact)
            [[ $# -ge 2 ]] || eac3_die '--artifact requires a path'
            artifact=$2
            shift 2
            ;;
        --version)
            [[ $# -ge 2 ]] || eac3_die '--version requires a value'
            version=$2
            shift 2
            ;;
        --reload-audio-stack)
            reload_audio=1
            shift
            ;;
        --reload-wireplumber)
            eac3_die '--reload-wireplumber is unsafe; use --reload-audio-stack'
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            eac3_die "unknown install option: $1"
            ;;
    esac
done

[[ -n $artifact && -f $artifact ]] || eac3_die 'a regular --artifact file is required'
[[ -n $version ]] || eac3_die '--version is required'
eac3_validate_version "$version"
eac3_assert_test_overrides_safe

target_home=${EAC3_HOME:-$HOME}
eac3_validate_home "$target_home"
eac3_require_not_quarantined "$target_home"

base_dir="$target_home/.local/share/steamos-eac3"
releases_dir="$base_dir/releases"
release_dir="$releases_dir/$version"
current_link="$base_dir/current"
plugin_relative=lib/alsa-lib/libasound_module_pcm_eac3.so
plugin_destination="$release_dir/$plugin_relative"
profile_relative=share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf
profile_destination="$release_dir/$profile_relative"
state_dir="${EAC3_STATE_DIR:-$target_home/.local/state/steamos-eac3}"
state_file="$state_dir/install.env"
asoundrc="$target_home/.asoundrc"
wireplumber_config="$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf"
render_dir=

cleanup() {
    [[ -z ${render_dir:-} ]] || rm -rf "$render_dir"
}
trap cleanup EXIT

eac3_check_compatibility yes ||
    eac3_die 'compatibility gate failed; no files were changed'

if [[ ${EAC3_SKIP_ELF_CHECK:-0} != 1 ]]; then
    command -v readelf >/dev/null 2>&1 || eac3_die 'readelf is required'
    command -v file >/dev/null 2>&1 || eac3_die 'file is required'
    file "$artifact" |
        grep -F 'ELF 64-bit LSB shared object, x86-64' >/dev/null ||
        eac3_die 'artifact is not an x86-64 ELF shared object'
    readelf -d "$artifact" |
        grep -F "Shared library: [$TARGET_LIBASOUND_SONAME]" >/dev/null ||
        eac3_die "artifact does not target $TARGET_LIBASOUND_SONAME"
    readelf -d "$artifact" |
        grep -F "Shared library: [$TARGET_LIBAVCODEC_SONAME]" >/dev/null ||
        eac3_die "artifact does not target $TARGET_LIBAVCODEC_SONAME"
    readelf -d "$artifact" |
        grep -F "Shared library: [$TARGET_LIBAVUTIL_SONAME]" >/dev/null ||
        eac3_die "artifact does not target $TARGET_LIBAVUTIL_SONAME"
    readelf -Ws "$artifact" |
        grep -F '_snd_pcm_steamos_eac3_open' >/dev/null ||
        eac3_die 'artifact does not export the steamos_eac3 ALSA entrypoint'
    if readelf -d "$artifact" |
        grep -E '\\((RPATH|RUNPATH)\\)' >/dev/null; then
        eac3_die 'artifact contains RPATH/RUNPATH; global or bundled library path substitution is forbidden'
    fi
fi

mkdir -p "$releases_dir" "$state_dir"
exec 9>"$state_dir/install.lock"
if command -v flock >/dev/null 2>&1; then
    flock -n 9 || eac3_die 'another install or rollback is running'
fi

render_dir=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-render.XXXXXX")
rendered_block="$render_dir/asoundrc.block"
rendered_wireplumber="$render_dir/99-steamos-eac3.conf"
plugin_current="$current_link/$plugin_relative"
profile_current="$current_link/$profile_relative"
eac3_replace_token '@PLUGIN_PATH@' "$plugin_current" \
    "$SCRIPT_DIR/templates/asoundrc.block.in" "$rendered_block"
eac3_replace_token '@PROFILE_SET_PATH@' "$profile_current" \
    "$SCRIPT_DIR/templates/99-steamos-eac3.conf.in" "$rendered_wireplumber"

release_manifest="$release_dir/manifest.env"
manifest_temp="$render_dir/manifest.env"
{
    eac3_write_state_value RELEASE_VERSION "$version"
    eac3_write_state_value PLUGIN_SHA256 "$(eac3_sha256 "$artifact")"
    eac3_write_state_value PROFILE_SHA256 "$(eac3_sha256 "$SCRIPT_DIR/templates/hdmi-eac3.conf")"
    eac3_write_state_value COMPAT_MANIFEST_SHA256 "$(eac3_sha256 "${EAC3_COMPAT_MANIFEST:-$SCRIPT_DIR/compatibility.env}")"
    eac3_write_state_value PROFILE_ID "$EAC3_PROFILE_ID"
    eac3_write_state_value PROFILE_LABEL "$EAC3_PROFILE_LABEL"
    eac3_write_state_value MAPPING_PRIORITY "$EAC3_MAPPING_PRIORITY"
    eac3_write_state_value PROFILE_PRIORITY "$EAC3_PROFILE_PRIORITY"
    eac3_write_state_value BITRATE_KBPS "$EAC3_BITRATE_KBPS"
} >"$manifest_temp"

asoundrc_existed=0
[[ -e $asoundrc ]] && asoundrc_existed=1
previous_wireplumber_sha=

if [[ -e $state_file ]]; then
    # Load prior ownership before conflict checks so a checksummed project
    # config may be upgraded atomically while user-modified files still fail
    # closed.
    # shellcheck disable=SC1090
    source "$state_file"
    [[ ${CURRENT_LINK:-} == "$current_link" ]] ||
        eac3_die "existing state does not own $current_link"
    [[ ${WIREPLUMBER_CONFIG:-} == "$wireplumber_config" ]] ||
        eac3_die "existing state does not own $wireplumber_config"
    [[ -n ${WIREPLUMBER_CONFIG_SHA256:-} ]] ||
        eac3_die 'existing state has no WirePlumber config checksum'
    [[ ${ASOUNDRC_EXISTED_BEFORE:-} == 0 ||
       ${ASOUNDRC_EXISTED_BEFORE:-} == 1 ]] ||
        eac3_die 'existing state has an invalid ASOUNDRC_EXISTED_BEFORE value'
    previous_wireplumber_sha=$WIREPLUMBER_CONFIG_SHA256
    # Preserve the fact that the file was originally absent across idempotent
    # reinstalls and upgrades.
    asoundrc_existed=$ASOUNDRC_EXISTED_BEFORE
fi

# Resolve every ownership/conflict condition before the first install write.
eac3_preflight_regular_file "$artifact" "$plugin_destination"
eac3_preflight_regular_file "$SCRIPT_DIR/templates/hdmi-eac3.conf" "$profile_destination"
eac3_preflight_regular_file "$manifest_temp" "$release_manifest"
eac3_preflight_managed_block "$rendered_block" "$asoundrc"
eac3_preflight_owned_regular_file \
    "$rendered_wireplumber" "$wireplumber_config" \
    "$previous_wireplumber_sha"
if [[ -e $current_link || -L $current_link ]]; then
    [[ -L $current_link ]] || eac3_die "refusing to replace non-symlink: $current_link"
    old_target=$(readlink "$current_link")
    [[ $old_target == "$releases_dir/"* ]] ||
        eac3_die "current link points outside the managed release directory: $old_target"
fi

# Complete the immutable release before exposing it through the current link.
eac3_atomic_install "$artifact" "$plugin_destination" 0755
eac3_atomic_install "$SCRIPT_DIR/templates/hdmi-eac3.conf" "$profile_destination" 0644

eac3_atomic_install "$manifest_temp" "$release_manifest" 0644

link_temp="$base_dir/.current.$$.tmp"
ln -s "$release_dir" "$link_temp"
# GNU mv follows a destination symlink-to-directory unless -T is supplied,
# which would strand the new link inside the previous release.  Prefer its
# atomic no-target-directory replacement.  The fallback keeps the script
# testable on BSD/macOS, where mv lacks -T, after the ownership checks above
# have proved that CURRENT_LINK is our managed symlink.
if ! mv -Tf "$link_temp" "$current_link" 2>/dev/null; then
    if [[ -e $current_link || -L $current_link ]]; then
        [[ -L $current_link ]] ||
            eac3_die "refusing to unlink non-symlink: $current_link"
        unlink "$current_link"
    fi
    mv -f "$link_temp" "$current_link"
fi

# Both edits are additive. The .asoundrc helper preserves all content outside
# its exact checksummed markers, and the WirePlumber filename is project-owned.
eac3_install_managed_block "$rendered_block" "$asoundrc"
eac3_atomic_replace_owned_file \
    "$rendered_wireplumber" "$wireplumber_config" 0644 \
    "$previous_wireplumber_sha"

state_temp="$render_dir/install.env"
{
    eac3_write_state_value RELEASE_VERSION "$version"
    eac3_write_state_value RELEASE_DIR "$release_dir"
    eac3_write_state_value CURRENT_LINK "$current_link"
    eac3_write_state_value PLUGIN_PATH "$plugin_destination"
    eac3_write_state_value PLUGIN_SHA256 "$(eac3_sha256 "$plugin_destination")"
    eac3_write_state_value PROFILE_PATH "$profile_destination"
    eac3_write_state_value PROFILE_SHA256 "$(eac3_sha256 "$profile_destination")"
    eac3_write_state_value ASOUNDRC "$asoundrc"
    eac3_write_state_value ASOUNDRC_EXISTED_BEFORE "$asoundrc_existed"
    eac3_write_state_value ASOUNDRC_BLOCK_SHA256 "$(eac3_sha256 "$rendered_block")"
    eac3_write_state_value WIREPLUMBER_CONFIG "$wireplumber_config"
    eac3_write_state_value WIREPLUMBER_CONFIG_SHA256 "$(eac3_sha256 "$rendered_wireplumber")"
    eac3_write_state_value PROFILE_ID "$EAC3_PROFILE_ID"
    eac3_write_state_value PROFILE_LABEL "$EAC3_PROFILE_LABEL"
    eac3_write_state_value MAPPING_PRIORITY "$EAC3_MAPPING_PRIORITY"
    eac3_write_state_value PROFILE_PRIORITY "$EAC3_PROFILE_PRIORITY"
} >"$state_temp"

state_install_temp=$(mktemp "$state_dir/.install.XXXXXX")
cp "$state_temp" "$state_install_temp"
chmod 0600 "$state_install_temp"
mv "$state_install_temp" "$state_file"

eac3_note "installed release $version without replacing any stock audio file"

if [[ $reload_audio -eq 1 ]]; then
    [[ ${EAC3_TEST_MODE:-0} != 1 ]] || eac3_die 'service reload is disabled in test mode'

    previous_profile=$(eac3_active_profile)
    previous_default_sink=$(eac3_default_sink)
    [[ -n $previous_profile ]] ||
        eac3_die 'could not capture the active HDMI profile before audio restart'

    eac3_restart_audio_stack

    for _ in {1..100}; do
        cards=$(pactl list cards 2>/dev/null || true)
        if [[ $cards == *"$EAC3_PROFILE_ID: $EAC3_PROFILE_LABEL"* ]]; then
            break
        fi
        sleep 0.1
    done
    "$SCRIPT_DIR/verify.sh" --runtime

    cards=$(pactl list cards)
    [[ $cards == *"$previous_profile:"* ]] ||
        eac3_die "previous profile did not survive integration reload: $previous_profile"
    pactl set-card-profile "$TARGET_WIREPLUMBER_DEVICE_NAME" "$previous_profile"
    for _ in {1..50}; do
        [[ $(eac3_active_profile) == "$previous_profile" ]] && break
        sleep 0.1
    done
    [[ $(eac3_active_profile) == "$previous_profile" ]] ||
        eac3_die "could not restore pre-reload profile: $previous_profile"

    if [[ -n $previous_default_sink ]]; then
        for _ in {1..50}; do
            eac3_sink_exists "$previous_default_sink" && break
            sleep 0.1
        done
        eac3_sink_exists "$previous_default_sink" ||
            eac3_die "pre-reload default sink did not return: $previous_default_sink"
        pactl set-default-sink "$previous_default_sink"
    fi
else
    eac3_note 'the audio stack was not restarted; the new profile is dormant until an explicit reload'
fi
