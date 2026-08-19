#!/usr/bin/env bash

fixture_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

create_target_fixture() {
    local fixture=$1
    local deploy_dir=$2
    local root="$fixture/root"
    local home="$fixture/home/deck"
    local manifest="$fixture/compatibility.env"
    local stock_profile stock_default valve_config
    local profile_sha default_sha valve_sha

    mkdir -p \
        "$root/etc/wireplumber/wireplumber.conf.d" \
        "$root/usr/share/alsa-card-profile/mixer/profile-sets" \
        "$root/proc/asound/card0/pcm3p" \
        "$root/sys/class/sound/card0/device" \
        "$home"

    printf '%s\n' \
        'ID=steamos' \
        'VERSION_ID="3.9"' \
        'BUILD_ID=20260721.1001' >"$root/etc/os-release"
    printf 'HDMI\n' >"$root/proc/asound/card0/id"
    printf '%s\n' \
        'card: 0' \
        'device: 3' \
        'subdevice: 0' \
        'stream: PLAYBACK' \
        'id: HDMI 0' >"$root/proc/asound/card0/pcm3p/info"
    printf '0x1002\n' >"$root/sys/class/sound/card0/device/vendor"
    printf '0xab30\n' >"$root/sys/class/sound/card0/device/device"
    printf '%s\n' \
        'monitor_present        1' \
        'eld_valid              1' \
        'sad_count              2' \
        'sad0_coding_type       [0x1] LPCM' \
        'sad0_channels          8' \
        'sad0_rates             [0xe0] 32000 44100 48000' \
        'sad1_coding_type       [0xa] E-AC-3/DD+ (Dolby Digital Plus)' \
        'sad1_channels          8' \
        'sad1_rates             [0xe0] 32000 44100 48000' \
        >"$root/proc/asound/card0/eld#0.0"

    stock_profile="$root/usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf"
    stock_default="$root/usr/share/alsa-card-profile/mixer/profile-sets/default.conf"
    valve_config="$root/etc/wireplumber/wireplumber.conf.d/alsa-card0.conf"
    printf 'fixture stock hdmi-ac3\n' >"$stock_profile"
    printf 'fixture stock default\n' >"$stock_default"
    printf 'fixture Valve WirePlumber rule\n' >"$valve_config"
    profile_sha=$(fixture_sha256 "$stock_profile")
    default_sha=$(fixture_sha256 "$stock_default")
    valve_sha=$(fixture_sha256 "$valve_config")

    awk \
        -v profile_sha="$profile_sha" \
        -v default_sha="$default_sha" \
        -v valve_sha="$valve_sha" '
            /^TARGET_STOCK_PROFILE_SET_SHA256=/ {
                print "TARGET_STOCK_PROFILE_SET_SHA256=" profile_sha
                next
            }
            /^TARGET_DEFAULT_PROFILE_SET_SHA256=/ {
                print "TARGET_DEFAULT_PROFILE_SET_SHA256=" default_sha
                next
            }
            /^TARGET_VALVE_WIREPLUMBER_CONFIG_SHA256=/ {
                print "TARGET_VALVE_WIREPLUMBER_CONFIG_SHA256=" valve_sha
                next
            }
            { print }
        ' "$deploy_dir/compatibility.env" >"$manifest"

    printf '%s\n' \
        'alsa-lib 1.2.14-1' \
        'alsa-plugins 1:1.2.12-4' \
        'ffmpeg 2:7.1.1-5' \
        'pipewire 1:1.6.4-1.10' \
        'wireplumber 0.5.14-1.6' >"$fixture/packages.txt"

    printf '%s\n' "$root" "$home" "$manifest"
}
