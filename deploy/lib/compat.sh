#!/usr/bin/env bash

eac3_read_os_value() {
    local key=$1
    local os_release=$2
    local value
    value=$(awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$os_release")
    value=${value#\"}
    value=${value%\"}
    printf '%s\n' "$value"
}

eac3_package_version() {
    local package=$1
    if [[ -n ${EAC3_PACKAGE_DB:-} ]]; then
        awk -v package="$package" '$1 == package { print; exit }' "$EAC3_PACKAGE_DB"
    else
        pacman -Q "$package" 2>/dev/null
    fi
}

eac3_eld_supports_target() {
    local eld=$1
    awk '
        $1 == "monitor_present" && $2 == "1" { present = 1 }
        $1 == "eld_valid" && $2 == "1" { valid = 1 }
        $1 ~ /^sad[0-9]+_coding_type$/ && $0 ~ /E-AC-3\/DD\+/ {
            sad = $1
            sub(/_coding_type$/, "", sad)
            eac3[sad] = 1
        }
        $1 ~ /^sad[0-9]+_channels$/ {
            sad = $1
            sub(/_channels$/, "", sad)
            channels[sad] = $2 + 0
        }
        $1 ~ /^sad[0-9]+_rates$/ {
            sad = $1
            sub(/_rates$/, "", sad)
            if ($0 ~ /(^|[[:space:]])48000([[:space:]]|$)/)
                rate48[sad] = 1
        }
        END {
            if (!present || !valid) exit 1
            for (sad in eac3)
                if (channels[sad] >= 6 && rate48[sad]) exit 0
            exit 1
        }
    ' "$eld"
}

eac3_check_static_compatibility() {
    local failed=0 actual expected path
    local os_release
    local -a packages

    eac3_assert_test_overrides_safe
    os_release=$(eac3_root_path /etc/os-release)
    [[ -r $os_release ]] || {
        printf 'missing OS release file: %s\n' "$os_release" >&2
        return 1
    }

    actual=$(eac3_read_os_value ID "$os_release")
    [[ $actual == "$TARGET_OS_ID" ]] || {
        printf 'OS ID mismatch: expected %s, got %s\n' "$TARGET_OS_ID" "$actual" >&2
        failed=1
    }
    actual=$(eac3_read_os_value VERSION_ID "$os_release")
    [[ $actual == "$TARGET_OS_VERSION_ID" ]] || {
        printf 'OS version mismatch: expected %s, got %s\n' "$TARGET_OS_VERSION_ID" "$actual" >&2
        failed=1
    }
    actual=$(eac3_read_os_value BUILD_ID "$os_release")
    [[ $actual == "$TARGET_OS_BUILD_ID" ]] || {
        printf 'SteamOS build mismatch: expected %s, got %s\n' "$TARGET_OS_BUILD_ID" "$actual" >&2
        failed=1
    }

    actual=${EAC3_UNAME_M:-$(uname -m)}
    [[ $actual == "$TARGET_ARCH" ]] || {
        printf 'architecture mismatch: expected %s, got %s\n' "$TARGET_ARCH" "$actual" >&2
        failed=1
    }

    packages=(
        "$TARGET_ALSA_LIB_PACKAGE"
        "$TARGET_ALSA_PLUGINS_PACKAGE"
        "$TARGET_FFMPEG_PACKAGE"
        "$TARGET_PIPEWIRE_PACKAGE"
        "$TARGET_WIREPLUMBER_PACKAGE"
    )
    for expected in "${packages[@]}"; do
        actual=$(eac3_package_version "${expected%% *}" || true)
        [[ $actual == "$expected" ]] || {
            printf 'package mismatch: expected "%s", got "%s"\n' "$expected" "${actual:-missing}" >&2
            failed=1
        }
    done

    while IFS='|' read -r path expected; do
        path=$(eac3_root_path "$path")
        if [[ ! -f $path ]]; then
            printf 'missing pinned stock file: %s\n' "$path" >&2
            failed=1
        else
            actual=$(eac3_sha256 "$path")
            [[ $actual == "$expected" ]] || {
                printf 'stock file checksum mismatch: %s\n' "$path" >&2
                failed=1
            }
        fi
    done <<EOF
$TARGET_STOCK_PROFILE_SET|$TARGET_STOCK_PROFILE_SET_SHA256
$TARGET_DEFAULT_PROFILE_SET|$TARGET_DEFAULT_PROFILE_SET_SHA256
$TARGET_VALVE_WIREPLUMBER_CONFIG|$TARGET_VALVE_WIREPLUMBER_CONFIG_SHA256
EOF

    [[ $failed -eq 0 ]]
}

eac3_check_compatibility() {
    local require_capability=${1:-yes}
    local failed=0 card_id pcm_info vendor device eld

    if ! eac3_check_static_compatibility; then
        failed=1
    fi

    card_id=$(eac3_root_path "/proc/asound/card${TARGET_ALSA_CARD_INDEX}/id")
    [[ -r $card_id && $(tr -d '[:space:]' <"$card_id") == "$TARGET_ALSA_CARD_ID" ]] || {
        printf 'ALSA card %s is not the pinned %s card\n' "$TARGET_ALSA_CARD_INDEX" "$TARGET_ALSA_CARD_ID" >&2
        failed=1
    }
    pcm_info=$(eac3_root_path "/proc/asound/card${TARGET_ALSA_CARD_INDEX}/pcm${TARGET_ALSA_DEVICE_INDEX}p/info")
    [[ -r $pcm_info ]] || {
        printf 'fixed HDMI PCM device is missing: card %s device %s\n' \
            "$TARGET_ALSA_CARD_INDEX" "$TARGET_ALSA_DEVICE_INDEX" >&2
        failed=1
    }
    if [[ -r $pcm_info ]]; then
        grep -Eq "^card:[[:space:]]+$TARGET_ALSA_CARD_INDEX$" "$pcm_info" || failed=1
        grep -Eq "^device:[[:space:]]+$TARGET_ALSA_DEVICE_INDEX$" "$pcm_info" || failed=1
        grep -Eq '^stream:[[:space:]]+PLAYBACK$' "$pcm_info" || failed=1
    fi

    vendor=$(eac3_root_path "/sys/class/sound/card${TARGET_ALSA_CARD_INDEX}/device/vendor")
    device=$(eac3_root_path "/sys/class/sound/card${TARGET_ALSA_CARD_INDEX}/device/device")
    [[ -r $vendor && $(tr -d '[:space:]' <"$vendor") == "$TARGET_PCI_VENDOR" ]] || {
        printf 'HDMI controller vendor does not match the pinned target\n' >&2
        failed=1
    }
    [[ -r $device && $(tr -d '[:space:]' <"$device") == "$TARGET_PCI_DEVICE" ]] || {
        printf 'HDMI controller device does not match the pinned target\n' >&2
        failed=1
    }

    if [[ $require_capability == yes ]]; then
        eld=$(eac3_root_path "$TARGET_ELD_FILE")
        if [[ ! -r $eld ]] || ! eac3_eld_supports_target "$eld"; then
            printf 'current HDMI ELD does not confirm E-AC-3, 48 kHz, and at least 6 channels\n' >&2
            failed=1
        fi
    fi

    [[ $failed -eq 0 ]]
}
