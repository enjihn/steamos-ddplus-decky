#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

EAC3_MANAGED_BEGIN='# BEGIN steamos-eac3 managed block v1'
EAC3_MANAGED_END='# END steamos-eac3 managed block v1'

eac3_die() {
    printf 'steamos-eac3: %s\n' "$*" >&2
    exit 1
}

eac3_note() {
    printf 'steamos-eac3: %s\n' "$*"
}

eac3_active_profile() {
    pactl list cards 2>/dev/null | awk \
        -v card="$TARGET_WIREPLUMBER_DEVICE_NAME" '
            $1 == "Name:" { in_card = ($2 == card) }
            in_card && $1 == "Active" && $2 == "Profile:" {
                print $3
                exit
            }
        '
}

eac3_default_sink() {
    pactl info 2>/dev/null | awk -F': ' '
        $1 == "Default Sink" {
            print $2
            exit
        }
    '
}

eac3_sink_exists() {
    local sink_name=$1
    pactl list sinks short 2>/dev/null | awk -v sink="$sink_name" '
        $2 == sink { found = 1 }
        END { exit !found }
    '
}

eac3_restart_audio_stack() {
    local units=(
        pipewire.service
        wireplumber.service
        pipewire-pulse.service
    )
    local before_pids=()
    local after_pid
    local cards
    local ready=0
    local i

    command -v systemctl >/dev/null 2>&1 ||
        eac3_die 'systemctl is required to restart the user audio stack'
    command -v pactl >/dev/null 2>&1 ||
        eac3_die 'pactl is required to verify the user audio stack'

    for i in "${!units[@]}"; do
        before_pids[i]=$(systemctl --user show "${units[i]}" \
            -p MainPID --value 2>/dev/null || printf 0)
    done

    systemctl --user restart "${units[@]}"

    for _ in {1..100}; do
        if systemctl --user is-active --quiet "${units[@]}" &&
           pactl info >/dev/null 2>&1; then
            cards=$(pactl list cards 2>/dev/null || true)
            if [[ $cards == *"Name: $TARGET_WIREPLUMBER_DEVICE_NAME"* ]]; then
                ready=1
                break
            fi
        fi
        sleep 0.1
    done
    [[ $ready -eq 1 ]] ||
        eac3_die 'PipeWire audio stack did not return with the HDMI card'

    for i in "${!units[@]}"; do
        after_pid=$(systemctl --user show "${units[i]}" \
            -p MainPID --value 2>/dev/null || printf 0)
        [[ $after_pid =~ ^[1-9][0-9]*$ ]] ||
            eac3_die "${units[i]} returned without a live main process"
        [[ $after_pid != "${before_pids[i]}" ]] ||
            eac3_die "${units[i]} did not actually restart"
    done

    eac3_note 'restarted PipeWire, WirePlumber, and pipewire-pulse'
}

eac3_sha256() {
    local path=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$path" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$path" | awk '{print $1}'
    else
        eac3_die 'neither sha256sum nor shasum is available'
    fi
}

eac3_validate_home() {
    local path=$1
    [[ $path == /* ]] || eac3_die "target home must be absolute: $path"
    [[ $path != *$'\n'* && $path != *'"'* && $path != *\\* ]] ||
        eac3_die 'target home contains a character unsafe for ALSA/WirePlumber configuration'
}

eac3_validate_version() {
    [[ $1 =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] ||
        eac3_die "invalid release version: $1"
}

eac3_require_not_quarantined() {
    local target_home=${1:-${EAC3_HOME:-${HOME:?HOME is not set}}}
    local record=$target_home/.local/state/steamos-eac3/persistence-quarantine.env
    local fragment=$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf.steamos-eac3-quarantined
    [[ ! -e $record && ! -L $record && ! -e $fragment && ! -L $fragment ]] ||
        eac3_die "integration is quarantined; audit and explicitly restore or roll back: $fragment"
}

eac3_root_path() {
    local path=$1
    local root=${EAC3_ROOT:-}
    [[ $path == /* ]] || eac3_die "internal path is not absolute: $path"
    if [[ -n $root ]]; then
        printf '%s%s\n' "${root%/}" "$path"
    else
        printf '%s\n' "$path"
    fi
}

eac3_assert_test_overrides_safe() {
    if [[ -n ${EAC3_ROOT:-} || -n ${EAC3_PACKAGE_DB:-} ||
          -n ${EAC3_UNAME_M:-} || -n ${EAC3_SKIP_ELF_CHECK:-} ]]; then
        [[ ${EAC3_TEST_MODE:-0} == 1 ]] ||
            eac3_die 'test overrides require EAC3_TEST_MODE=1'
    fi
}

eac3_replace_token() {
    local token=$1
    local replacement=$2
    local source=$3
    local destination=$4

    awk -v token="$token" -v replacement="$replacement" '
        {
            while ((at = index($0, token)) != 0)
                $0 = substr($0, 1, at - 1) replacement substr($0, at + length(token))
            print
        }
    ' "$source" >"$destination"
}

eac3_atomic_install() {
    local source=$1
    local destination=$2
    local mode=${3:-0644}
    local destination_dir temp source_sha destination_sha

    destination_dir=$(dirname "$destination")
    mkdir -p "$destination_dir"
    source_sha=$(eac3_sha256 "$source")

    if [[ -e $destination || -L $destination ]]; then
        [[ -f $destination && ! -L $destination ]] ||
            eac3_die "refusing to replace non-regular managed path: $destination"
        destination_sha=$(eac3_sha256 "$destination")
        [[ $destination_sha == "$source_sha" ]] ||
            eac3_die "refusing to overwrite changed or unmanaged file: $destination"
        chmod "$mode" "$destination"
        return 0
    fi

    temp=$(mktemp "$destination_dir/.steamos-eac3.XXXXXX")
    cp "$source" "$temp"
    chmod "$mode" "$temp"
    mv "$temp" "$destination"
}

eac3_atomic_replace_owned_file() {
    local source=$1
    local destination=$2
    local mode=${3:-0644}
    local previous_sha=${4:-}
    local destination_dir temp source_sha destination_sha

    destination_dir=$(dirname "$destination")
    mkdir -p "$destination_dir"
    source_sha=$(eac3_sha256 "$source")

    if [[ -e $destination || -L $destination ]]; then
        [[ -f $destination && ! -L $destination ]] ||
            eac3_die "refusing to replace non-regular managed path: $destination"
        destination_sha=$(eac3_sha256 "$destination")
        if [[ $destination_sha == "$source_sha" ]]; then
            chmod "$mode" "$destination"
            return 0
        fi
        [[ -n $previous_sha && $destination_sha == "$previous_sha" ]] ||
            eac3_die "refusing to overwrite changed or unmanaged file: $destination"
    fi

    temp=$(mktemp "$destination_dir/.steamos-eac3.XXXXXX")
    cp "$source" "$temp"
    chmod "$mode" "$temp"
    mv "$temp" "$destination"
}

eac3_preflight_regular_file() {
    local source=$1
    local destination=$2

    if [[ -e $destination || -L $destination ]]; then
        [[ -f $destination && ! -L $destination ]] ||
            eac3_die "refusing to replace non-regular managed path: $destination"
        [[ $(eac3_sha256 "$destination") == "$(eac3_sha256 "$source")" ]] ||
            eac3_die "refusing to overwrite changed or unmanaged file: $destination"
    fi
}

eac3_preflight_owned_regular_file() {
    local source=$1
    local destination=$2
    local previous_sha=${3:-}
    local destination_sha source_sha

    if [[ -e $destination || -L $destination ]]; then
        [[ -f $destination && ! -L $destination ]] ||
            eac3_die "refusing to replace non-regular managed path: $destination"
        destination_sha=$(eac3_sha256 "$destination")
        source_sha=$(eac3_sha256 "$source")
        [[ $destination_sha == "$source_sha" ||
           (-n $previous_sha && $destination_sha == "$previous_sha") ]] ||
            eac3_die "refusing to overwrite changed or unmanaged file: $destination"
    fi
}

eac3_extract_managed_block() {
    local source=$1
    local destination=$2
    awk -v begin="$EAC3_MANAGED_BEGIN" -v end="$EAC3_MANAGED_END" '
        $0 == begin {
            if (inside || seen) exit 20
            inside = 1
            seen = 1
        }
        inside { print }
        $0 == end && inside { inside = 0 }
        END {
            if (!seen || inside) exit 21
        }
    ' "$source" >"$destination"
}

eac3_count_marker() {
    local marker=$1
    local source=$2
    awk -v marker="$marker" '$0 == marker { count++ } END { print count + 0 }' "$source"
}

eac3_install_managed_block() {
    local block=$1
    local destination=$2
    local expected_sha existing_block temp destination_dir
    local begin_count=0 end_count=0

    expected_sha=$(eac3_sha256 "$block")
    destination_dir=$(dirname "$destination")
    mkdir -p "$destination_dir"

    if [[ -e $destination ]]; then
        [[ -f $destination && ! -L $destination ]] ||
            eac3_die "refusing to edit non-regular file: $destination"
        begin_count=$(eac3_count_marker "$EAC3_MANAGED_BEGIN" "$destination")
        end_count=$(eac3_count_marker "$EAC3_MANAGED_END" "$destination")
        if [[ $begin_count -ne $end_count || $begin_count -gt 1 ]]; then
            eac3_die "malformed managed markers in $destination"
        fi
        if [[ $begin_count -eq 1 ]]; then
            existing_block=$(mktemp "$destination_dir/.steamos-eac3-block.XXXXXX")
            if ! eac3_extract_managed_block "$destination" "$existing_block"; then
                rm -f "$existing_block"
                eac3_die "could not extract managed block from $destination"
            fi
            if [[ $(eac3_sha256 "$existing_block") != "$expected_sha" ]]; then
                rm -f "$existing_block"
                eac3_die "managed block was changed; refusing to overwrite $destination"
            fi
            rm -f "$existing_block"
            return 0
        fi
        if grep -Eq '^[[:space:]]*(pcm_type\\.steamos_eac3_impl|pcm\\.steamos_eac3)([[:space:]]|\\{)' "$destination"; then
            eac3_die "unmanaged steamos-eac3 ALSA definitions already exist in $destination"
        fi
    fi

    temp=$(mktemp "$destination_dir/.steamos-eac3-asoundrc.XXXXXX")
    if [[ -s $destination ]]; then
        cp "$destination" "$temp"
        if [[ $(tail -c 1 "$destination" | wc -l | tr -d ' ') == 0 ]]; then
            printf '\n' >>"$temp"
        fi
    fi
    command cat "$block" >>"$temp"
    chmod 0644 "$temp"
    mv "$temp" "$destination"
}

eac3_preflight_managed_block() {
    local block=$1
    local destination=$2
    local expected_sha existing_block destination_dir
    local begin_count=0 end_count=0

    [[ -e $destination ]] || return 0
    [[ -f $destination && ! -L $destination ]] ||
        eac3_die "refusing to edit non-regular file: $destination"

    begin_count=$(eac3_count_marker "$EAC3_MANAGED_BEGIN" "$destination")
    end_count=$(eac3_count_marker "$EAC3_MANAGED_END" "$destination")
    [[ $begin_count -eq $end_count && $begin_count -le 1 ]] ||
        eac3_die "malformed managed markers in $destination"

    if [[ $begin_count -eq 1 ]]; then
        destination_dir=$(dirname "$destination")
        existing_block=$(mktemp "$destination_dir/.steamos-eac3-block.XXXXXX")
        if ! eac3_extract_managed_block "$destination" "$existing_block"; then
            rm -f "$existing_block"
            eac3_die "could not extract managed block from $destination"
        fi
        expected_sha=$(eac3_sha256 "$block")
        if [[ $(eac3_sha256 "$existing_block") != "$expected_sha" ]]; then
            rm -f "$existing_block"
            eac3_die "managed block was changed; refusing to overwrite $destination"
        fi
        rm -f "$existing_block"
    elif grep -Eq '^[[:space:]]*(pcm_type\\.steamos_eac3_impl|pcm\\.steamos_eac3)([[:space:]]|\\{)' "$destination"; then
        eac3_die "unmanaged steamos-eac3 ALSA definitions already exist in $destination"
    fi
}

eac3_remove_managed_block() {
    local block=$1
    local destination=$2
    local destination_existed_before=${3:-1}
    local destination_dir current_block expected_sha temp
    local begin_count end_count

    [[ -e $destination ]] || return 0
    [[ -f $destination && ! -L $destination ]] ||
        eac3_die "refusing to edit non-regular file: $destination"

    begin_count=$(eac3_count_marker "$EAC3_MANAGED_BEGIN" "$destination")
    end_count=$(eac3_count_marker "$EAC3_MANAGED_END" "$destination")
    if [[ $begin_count -eq 0 && $end_count -eq 0 ]]; then
        return 0
    fi
    [[ $begin_count -eq 1 && $end_count -eq 1 ]] ||
        eac3_die "malformed managed markers in $destination"

    destination_dir=$(dirname "$destination")
    current_block=$(mktemp "$destination_dir/.steamos-eac3-block.XXXXXX")
    eac3_extract_managed_block "$destination" "$current_block" ||
        eac3_die "could not extract managed block from $destination"
    expected_sha=$(eac3_sha256 "$block")
    if [[ $(eac3_sha256 "$current_block") != "$expected_sha" ]]; then
        rm -f "$current_block"
        eac3_die "managed block was changed; refusing to remove it from $destination"
    fi
    rm -f "$current_block"

    temp=$(mktemp "$destination_dir/.steamos-eac3-asoundrc.XXXXXX")
    awk -v begin="$EAC3_MANAGED_BEGIN" -v end="$EAC3_MANAGED_END" '
        $0 == begin { inside = 1; next }
        $0 == end && inside { inside = 0; next }
        !inside { print }
    ' "$destination" >"$temp"

    if [[ $destination_existed_before == 0 && ! -s $temp ]]; then
        rm -f "$temp" "$destination"
    else
        chmod 0644 "$temp"
        mv "$temp" "$destination"
    fi
}

eac3_write_state_value() {
    local key=$1
    local value=$2
    printf '%s=' "$key"
    printf '%q' "$value"
    printf '\n'
}
