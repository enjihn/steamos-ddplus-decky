#!/usr/bin/env bash

# Shared fail-closed helpers for the additive DD+ 7.1 activation overlay.
# Callers source lib/common.sh and compatibility.env before this file.

EAC371_MANAGED_BEGIN='# BEGIN steamos-eac3-7.1 managed block v1'
EAC371_MANAGED_END='# END steamos-eac3-7.1 managed block v1'
EAC371_PROFILE_ID=output:hdmi-eac3-surround71
EAC371_PROFILE_LABEL='Digital Surround 7.1 (HDMI/eARC, Dolby Digital Plus)'
EAC371_SINK_NAME=alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71

eac371_eld_supports_target() {
    local eld=$1
    awk '
        function parse_speaker_mask(value, digits, nibble, result, index_) {
            if (value !~ /^\[0[xX][[:xdigit:]]+\]$/)
                return -1
            value = substr(value, 4, length(value) - 4)
            # Linux exposes this CTA speaker-allocation field as a 16-bit
            # mask. Reject wider values instead of relying on awk integer
            # overflow or silently accepting malformed capability data.
            if (length(value) < 1 || length(value) > 4)
                return -1
            value = tolower(value)
            digits = "0123456789abcdef"
            result = 0
            for (index_ = 1; index_ <= length(value); index_++) {
                nibble = index(digits, substr(value, index_, 1)) - 1
                if (nibble < 0)
                    return -1
                result = (result * 16) + nibble
            }
            return result
        }
        function contains_required_bits(value, required,
                                        value_bit, required_bit) {
            while (required > 0) {
                value_bit = value % 2
                required_bit = required % 2
                if (required_bit && !value_bit)
                    return 0
                value = int(value / 2)
                required = int(required / 2)
            }
            return 1
        }
        $1 == "monitor_present" && $2 == "1" { present = 1 }
        $1 == "eld_valid" && $2 == "1" { valid = 1 }
        $1 == "speakers" {
            speaker_mask = parse_speaker_mask($2)
            # 0x4f is the minimum 7.1 allocation used by the paired-
            # substream encoder. A sink may truthfully advertise additional
            # positions (for example 0xffff); require the target as a subset.
            if (speaker_mask >= 0 &&
                contains_required_bits(speaker_mask, 79)) {
                allocation = 1
                for (field = 3; field <= NF; field++) {
                    if ($field == "RL/RR") speaker_rlrr = 1
                    if ($field == "RLC/RRC") speaker_rlcrrc = 1
                }
            }
        }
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
            if (!present || !valid || !allocation ||
                !speaker_rlrr || !speaker_rlcrrc)
                exit 1
            for (sad in eac3)
                if (channels[sad] >= 8 && rate48[sad]) exit 0
            exit 1
        }
    ' "$eld"
}

eac371_require_live_eld() {
    local eld
    eld=$(eac3_root_path "$TARGET_ELD_FILE")
    [[ -r $eld ]] && eac371_eld_supports_target "$eld" ||
        eac3_die 'live ELD does not confirm DD+ 7.1: monitor/ELD valid, E-AC-3 8ch/48k, and a speaker allocation containing required 0x4f bits with RL/RR and RLC/RRC are required'
}

eac371_init_paths() {
    local component

    EAC371_TARGET_HOME=${EAC3_HOME:-${EAC3_71_HOME:-${HOME:?HOME is not set}}}
    eac3_validate_home "$EAC371_TARGET_HOME"
    [[ $EAC371_TARGET_HOME != / &&
       $EAC371_TARGET_HOME =~ ^/[A-Za-z0-9._/-]+$ ]] ||
        eac3_die "unsafe or broad DD+ 7.1 target home: $EAC371_TARGET_HOME"
    IFS=/ read -r -a eac371_home_components <<<"${EAC371_TARGET_HOME#/}"
    for component in "${eac371_home_components[@]}"; do
        [[ -n $component && $component != . && $component != .. ]] ||
            eac3_die "unsafe DD+ 7.1 target-home component: $EAC371_TARGET_HOME"
    done
    if [[ ${EAC3_TEST_MODE:-0} != 1 &&
          (-n ${EAC3_STATE_DIR:-} || -n ${EAC3_71_STATE_DIR:-}) ]]; then
        eac3_die 'state-directory overrides are restricted to test mode'
    fi
    EAC371_LEGACY_STATE_DIR=${EAC3_STATE_DIR:-$EAC371_TARGET_HOME/.local/state/steamos-eac3}
    EAC371_LEGACY_STATE=$EAC371_LEGACY_STATE_DIR/install.env
    EAC371_STATE_DIR=${EAC3_71_STATE_DIR:-$EAC371_TARGET_HOME/.local/state/steamos-eac3-71}
    EAC371_STATE=$EAC371_STATE_DIR/active.env
    EAC371_JOURNAL=$EAC371_STATE_DIR/transaction.env
    EAC371_BASE=$EAC371_TARGET_HOME/.local/share/steamos-eac3-71
    EAC371_CANDIDATE=$EAC371_BASE/candidate
    mkdir -p "$EAC371_STATE_DIR"
    [[ -d $EAC371_STATE_DIR && ! -L $EAC371_STATE_DIR ]] ||
        eac3_die "DD+ 7.1 state directory is not a real directory: $EAC371_STATE_DIR"
}

eac371_validate_simple_state_value() {
    local value=$1 context=$2
    [[ -n $value && $value =~ ^[0-9A-Za-z_./:+-]+$ ]] ||
        eac3_die "$context contains an unsafe or empty value"
}

eac371_validate_ignored_state_value() {
    local value=$1 context=$2
    [[ -n $value && $value =~ ^[0-9A-Za-z_./:+,\\\(\)\ -]+$ ]] ||
        eac3_die "$context contains unsupported state encoding"
}

eac371_assign_state_value() {
    local key=$1 value=$2 context=$3
    eac371_validate_simple_state_value "$value" "$context $key"
    printf -v "$key" '%s' "$value"
}

eac371_parse_legacy_state() {
    local file=$1 line key value seen='|'
    local assigned=(
        RELEASE_VERSION RELEASE_DIR CURRENT_LINK PLUGIN_PATH PLUGIN_SHA256
        PROFILE_PATH PROFILE_SHA256 ASOUNDRC ASOUNDRC_BLOCK_SHA256
        WIREPLUMBER_CONFIG WIREPLUMBER_CONFIG_SHA256 PROFILE_ID
    )
    local item
    for item in "${assigned[@]}"; do unset "$item"; done

    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line == *=* ]] || eac3_die 'legacy install state contains a malformed line'
        key=${line%%=*}
        value=${line#*=}
        [[ $seen != *"|$key|"* ]] || eac3_die "legacy install state repeats $key"
        seen+="$key|"
        case $key in
            RELEASE_VERSION|RELEASE_DIR|CURRENT_LINK|PLUGIN_PATH|PLUGIN_SHA256|\
            PROFILE_PATH|PROFILE_SHA256|ASOUNDRC|ASOUNDRC_BLOCK_SHA256|\
            WIREPLUMBER_CONFIG|WIREPLUMBER_CONFIG_SHA256|PROFILE_ID)
                eac371_assign_state_value "$key" "$value" 'legacy install state'
                ;;
            ASOUNDRC_EXISTED_BEFORE|MAPPING_PRIORITY|PROFILE_PRIORITY)
                eac371_validate_simple_state_value "$value" "legacy install state $key"
                ;;
            PROFILE_LABEL)
                eac371_validate_ignored_state_value "$value" "legacy install state $key"
                ;;
            *) eac3_die "legacy install state contains unknown key $key" ;;
        esac
    done <"$file"
}

eac371_parse_active_state() {
    local file=$1 line key value seen='|'
    local allowed=(
        ACTIVATED_AT ACTIVATION_DIR LEGACY_STATE_SHA256 LEGACY_RUNTIME_PROFILE_PATH
        RELEASE_VERSION RELEASE_DIR CANDIDATE_MANIFEST_SHA256 PLUGIN_PATH
        PLUGIN_SHA256 PROFILE_PATH PROFILE_SHA256 ALSA_BLOCK_PATH ALSA_BLOCK_SHA256
        ASOUNDRC ASOUNDRC_BEFORE_SHA256 ASOUNDRC_ACTIVE_SHA256 ASOUNDRC_BACKUP
        WIREPLUMBER_CONFIG WIREPLUMBER_BEFORE_SHA256 WIREPLUMBER_ACTIVE_SHA256
        WIREPLUMBER_BACKUP PROFILE_ID SINK_NAME RELOAD_PERFORMED
    )
    local item
    for item in "${allowed[@]}"; do unset "$item"; done

    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line == *=* ]] || eac3_die 'DD+ 7.1 state contains a malformed line'
        key=${line%%=*}
        value=${line#*=}
        [[ $seen != *"|$key|"* ]] || eac3_die "DD+ 7.1 state repeats $key"
        seen+="$key|"
        case $key in
            ACTIVATED_AT|ACTIVATION_DIR|LEGACY_STATE_SHA256|LEGACY_RUNTIME_PROFILE_PATH|\
            RELEASE_VERSION|RELEASE_DIR|CANDIDATE_MANIFEST_SHA256|PLUGIN_PATH|\
            PLUGIN_SHA256|PROFILE_PATH|PROFILE_SHA256|ALSA_BLOCK_PATH|ALSA_BLOCK_SHA256|\
            ASOUNDRC|ASOUNDRC_BEFORE_SHA256|ASOUNDRC_ACTIVE_SHA256|ASOUNDRC_BACKUP|\
            WIREPLUMBER_CONFIG|WIREPLUMBER_BEFORE_SHA256|WIREPLUMBER_ACTIVE_SHA256|\
            WIREPLUMBER_BACKUP|PROFILE_ID|SINK_NAME|RELOAD_PERFORMED)
                eac371_assign_state_value "$key" "$value" 'DD+ 7.1 state'
                ;;
            *) eac3_die "DD+ 7.1 state contains unknown key $key" ;;
        esac
    done <"$file"
}

eac371_parse_journal() {
    local file=$1 line key value seen='|'
    local allowed=(
        JOURNAL_VERSION TRANSACTION_TYPE ACTIVATION_DIR ASOUNDRC_DEST
        ASOUNDRC_ROLLBACK_SOURCE ASOUNDRC_ROLLBACK_SHA256 ASOUNDRC_TRANSACTION_SHA256
        WIREPLUMBER_DEST WIREPLUMBER_ROLLBACK_SOURCE WIREPLUMBER_ROLLBACK_SHA256
        WIREPLUMBER_TRANSACTION_SHA256 RELOAD_REQUESTED RUNTIME_PROFILE
        RUNTIME_DEFAULT RUNTIME_SINK RUNTIME_PROFILE_SET DEACTIVATED_STATE
    )
    local item
    for item in "${allowed[@]}"; do unset "$item"; done

    [[ -f $file && ! -L $file ]] || eac3_die 'DD+ 7.1 transaction journal is not a regular file'
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line == *=* ]] || eac3_die 'DD+ 7.1 transaction journal contains a malformed line'
        key=${line%%=*}
        value=${line#*=}
        [[ $seen != *"|$key|"* ]] || eac3_die "DD+ 7.1 transaction journal repeats $key"
        seen+="$key|"
        case $key in
            JOURNAL_VERSION|TRANSACTION_TYPE|ACTIVATION_DIR|ASOUNDRC_DEST|\
            ASOUNDRC_ROLLBACK_SOURCE|ASOUNDRC_ROLLBACK_SHA256|ASOUNDRC_TRANSACTION_SHA256|\
            WIREPLUMBER_DEST|WIREPLUMBER_ROLLBACK_SOURCE|WIREPLUMBER_ROLLBACK_SHA256|\
            WIREPLUMBER_TRANSACTION_SHA256|RELOAD_REQUESTED|RUNTIME_PROFILE|\
            RUNTIME_DEFAULT|RUNTIME_SINK|RUNTIME_PROFILE_SET|DEACTIVATED_STATE)
                eac371_assign_state_value "$key" "$value" 'DD+ 7.1 transaction journal'
                ;;
            *) eac3_die "DD+ 7.1 transaction journal contains unknown key $key" ;;
        esac
    done <"$file"

    for item in "${allowed[@]}"; do
        [[ -n ${!item:-} ]] || eac3_die "DD+ 7.1 transaction journal is missing $item"
    done
    [[ $JOURNAL_VERSION == 1 &&
       ($TRANSACTION_TYPE == activate || $TRANSACTION_TYPE == deactivate) &&
       ($RELOAD_REQUESTED == 0 || $RELOAD_REQUESTED == 1) ]] ||
        eac3_die 'DD+ 7.1 transaction journal identity is invalid'
    for item in ASOUNDRC_ROLLBACK_SHA256 ASOUNDRC_TRANSACTION_SHA256 \
        WIREPLUMBER_ROLLBACK_SHA256 WIREPLUMBER_TRANSACTION_SHA256; do
        [[ ${!item} =~ ^[0-9a-f]{64}$ ]] ||
            eac3_die "DD+ 7.1 transaction journal has invalid digest $item"
    done
    [[ $ACTIVATION_DIR == "$EAC371_STATE_DIR/activations/"* &&
       ${ACTIVATION_DIR#"$EAC371_STATE_DIR/activations/"} =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+$ ]] ||
        eac3_die 'DD+ 7.1 transaction activation directory is invalid'
    [[ $ASOUNDRC_DEST == "$EAC371_TARGET_HOME/.asoundrc" &&
       $WIREPLUMBER_DEST == "$EAC371_TARGET_HOME/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" ]] ||
        eac3_die 'DD+ 7.1 transaction destinations are outside the managed paths'
    case $TRANSACTION_TYPE in
        activate)
            [[ $ASOUNDRC_ROLLBACK_SOURCE == "$ACTIVATION_DIR/asoundrc.before" &&
               $WIREPLUMBER_ROLLBACK_SOURCE == "$ACTIVATION_DIR/99-steamos-eac3.conf.before" &&
               $DEACTIVATED_STATE == NONE ]] ||
                eac3_die 'DD+ 7.1 activation journal paths are invalid'
            if [[ $RELOAD_REQUESTED == 0 ]]; then
                [[ $RUNTIME_PROFILE_SET == NONE ]] ||
                    eac3_die 'no-reload activation journal contains a runtime profile set'
            else
                [[ $RUNTIME_PROFILE_SET == \
                   "$EAC371_TARGET_HOME/.local/share/steamos-eac3/current/share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf" ]] ||
                    eac3_die 'activation journal legacy runtime profile set is invalid'
            fi
            ;;
        deactivate)
            [[ $ASOUNDRC_ROLLBACK_SOURCE == "$ACTIVATION_DIR/asoundrc.active" &&
               $WIREPLUMBER_ROLLBACK_SOURCE == "$ACTIVATION_DIR/99-steamos-eac3.conf" &&
               $DEACTIVATED_STATE == "$EAC371_STATE_DIR/deactivated-"* &&
               ${DEACTIVATED_STATE#"$EAC371_STATE_DIR/deactivated-"} =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+\.env$ ]] ||
                eac3_die 'DD+ 7.1 deactivation journal paths are invalid'
            if [[ $RELOAD_REQUESTED == 0 ]]; then
                [[ $RUNTIME_PROFILE_SET == NONE ]] ||
                    eac3_die 'no-reload deactivation journal contains a runtime profile set'
            else
                [[ $RUNTIME_PROFILE_SET == "$ACTIVATION_DIR/hdmi-eac3-71.conf" ]] ||
                    eac3_die 'deactivation journal combined runtime profile set is invalid'
            fi
            ;;
    esac
}

eac371_publish_new_file() {
    local source=$1 destination=$2 mode=${3:-0600}
    local directory temp
    [[ ! -e $destination && ! -L $destination ]] ||
        eac3_die "refusing to replace existing transaction path: $destination"
    directory=$(dirname "$destination")
    temp=$(mktemp "$directory/.steamos-eac3-71-publish.XXXXXX")
    cp "$source" "$temp"
    chmod "$mode" "$temp"
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        command -v sync >/dev/null 2>&1 ||
            eac3_die 'sync is required for durable DD+ 7.1 transactions'
        # GNU sync -f flushes the containing filesystem.  This makes the
        # prepared file and any earlier rollback assets durable before the
        # journal or state name can become visible.
        sync -f "$temp"
    fi
    if ! ln "$temp" "$destination"; then
        rm -f "$temp"
        eac3_die "could not atomically publish transaction path: $destination"
    fi
    rm -f "$temp"
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        command -v sync >/dev/null 2>&1 ||
            eac3_die 'sync is required for durable DD+ 7.1 transactions'
        sync -f "$destination"
        sync -f "$directory"
    fi
}

eac371_require_no_journal() {
    [[ ! -e $EAC371_JOURNAL && ! -L $EAC371_JOURNAL ]] ||
        eac3_die "unfinished DD+ 7.1 transaction exists; run recover-7.1.sh: $EAC371_JOURNAL"
}

eac371_open_lock() {
    local path=$1 fd=$2 descriptor
    if [[ -e $path || -L $path ]]; then
        [[ -f $path && ! -L $path ]] ||
            eac3_die "transaction lock is not a regular file: $path"
    else
        (umask 077; set -o noclobber; : >"$path") 2>/dev/null || true
        [[ -f $path && ! -L $path ]] ||
            eac3_die "could not safely create transaction lock: $path"
    fi
    case $fd in
        8) exec 8<>"$path"; descriptor=/proc/$$/fd/8 ;;
        9) exec 9<>"$path"; descriptor=/proc/$$/fd/9 ;;
        *) eac3_die "unsupported transaction lock descriptor: $fd" ;;
    esac
    [[ -f $path && ! -L $path ]] ||
        eac3_die "transaction lock changed while opening: $path"
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        [[ -e $descriptor && $path -ef $descriptor ]] ||
            eac3_die "transaction lock identity changed while opening: $path"
    fi
}

eac371_lock_both() {
    mkdir -p "$EAC371_LEGACY_STATE_DIR" "$EAC371_STATE_DIR"
    [[ -d $EAC371_LEGACY_STATE_DIR && ! -L $EAC371_LEGACY_STATE_DIR &&
       -d $EAC371_STATE_DIR && ! -L $EAC371_STATE_DIR ]] ||
        eac3_die 'transaction state paths must be real directories'
    command -v flock >/dev/null 2>&1 || {
        [[ ${EAC3_TEST_MODE:-0} == 1 ]] ||
            eac3_die 'flock is required for coordinated 5.1/7.1 transactions'
        return 0
    }
    eac371_open_lock "$EAC371_LEGACY_STATE_DIR/install.lock" 8
    flock -n 8 || eac3_die 'legacy DD+ install/rollback is already running'
    eac371_open_lock "$EAC371_STATE_DIR/activation.lock" 9
    flock -n 9 || eac3_die 'another DD+ 7.1 transaction is already running'
}

eac371_require_legacy_install() {
    local allow_wp_overlay=${1:-0}
    local block
    local required=(
        RELEASE_VERSION RELEASE_DIR CURRENT_LINK PLUGIN_PATH PLUGIN_SHA256
        PROFILE_PATH PROFILE_SHA256 ASOUNDRC ASOUNDRC_BLOCK_SHA256
        WIREPLUMBER_CONFIG WIREPLUMBER_CONFIG_SHA256 PROFILE_ID
    )

    [[ -r $EAC371_LEGACY_STATE && -f $EAC371_LEGACY_STATE &&
       ! -L $EAC371_LEGACY_STATE ]] ||
        eac3_die "missing verified legacy install state: $EAC371_LEGACY_STATE"
    eac371_parse_legacy_state "$EAC371_LEGACY_STATE"
    local key
    for key in "${required[@]}"; do
        [[ -n ${!key:-} ]] || eac3_die "legacy install state is missing $key"
    done
    for key in PLUGIN_SHA256 PROFILE_SHA256 ASOUNDRC_BLOCK_SHA256 \
        WIREPLUMBER_CONFIG_SHA256; do
        [[ ${!key} =~ ^[0-9a-f]{64}$ ]] ||
            eac3_die "legacy install state has invalid digest $key"
    done
    eac3_validate_version "$RELEASE_VERSION"
    [[ $RELEASE_DIR == "$EAC371_TARGET_HOME/.local/share/steamos-eac3/releases/$RELEASE_VERSION" ]] ||
        eac3_die 'legacy release path is outside its managed tree'
    [[ $CURRENT_LINK == "$EAC371_TARGET_HOME/.local/share/steamos-eac3/current" ]] ||
        eac3_die 'legacy current link is outside its managed tree'
    [[ $PLUGIN_PATH == "$RELEASE_DIR/lib/alsa-lib/libasound_module_pcm_eac3.so" ]] ||
        eac3_die 'legacy plugin path is outside its release'
    [[ $PROFILE_PATH == "$RELEASE_DIR/share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf" ]] ||
        eac3_die 'legacy profile path is outside its release'
    [[ $ASOUNDRC == "$EAC371_TARGET_HOME/.asoundrc" ]] ||
        eac3_die 'legacy ALSA path is unexpected'
    [[ $WIREPLUMBER_CONFIG == "$EAC371_TARGET_HOME/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" ]] ||
        eac3_die 'legacy WirePlumber path is unexpected'
    [[ -L $CURRENT_LINK && $(readlink "$CURRENT_LINK") == "$RELEASE_DIR" ]] ||
        eac3_die 'legacy current release link changed'
    [[ -f $PLUGIN_PATH && ! -L $PLUGIN_PATH &&
       $(eac3_sha256 "$PLUGIN_PATH") == "$PLUGIN_SHA256" ]] ||
        eac3_die 'legacy plugin checksum changed'
    [[ -f $PROFILE_PATH && ! -L $PROFILE_PATH &&
       $(eac3_sha256 "$PROFILE_PATH") == "$PROFILE_SHA256" ]] ||
        eac3_die 'legacy profile checksum changed'
    [[ -f $WIREPLUMBER_CONFIG && ! -L $WIREPLUMBER_CONFIG ]] ||
        eac3_die 'legacy WirePlumber path is no longer a regular file'
    if [[ $allow_wp_overlay != 1 ]]; then
        [[ $(eac3_sha256 "$WIREPLUMBER_CONFIG") == "$WIREPLUMBER_CONFIG_SHA256" ]] ||
            eac3_die 'legacy WirePlumber checksum changed'
    fi
    [[ -f $ASOUNDRC && ! -L $ASOUNDRC ]] ||
        eac3_die 'legacy ALSA configuration is not a regular file'
    block=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-legacy-block.XXXXXX")
    if ! eac3_extract_managed_block "$ASOUNDRC" "$block" ||
       [[ $(eac3_sha256 "$block") != "$ASOUNDRC_BLOCK_SHA256" ]]; then
        rm -f "$block"
        eac3_die 'legacy ALSA managed block changed'
    fi
    rm -f "$block"
    [[ $PROFILE_ID == "$EAC3_PROFILE_ID" ]] ||
        eac3_die 'legacy profile identity changed'
    EAC371_LEGACY_STATE_SHA256=$(eac3_sha256 "$EAC371_LEGACY_STATE")
    EAC371_LEGACY_RELEASE_VERSION=$RELEASE_VERSION
    EAC371_LEGACY_RELEASE_DIR=$RELEASE_DIR
    EAC371_LEGACY_PROFILE_PATH=$PROFILE_PATH
    EAC371_LEGACY_PROFILE_ID=$PROFILE_ID
    EAC371_LEGACY_WIREPLUMBER_SHA256=$WIREPLUMBER_CONFIG_SHA256
}

eac371_verify_private_link_topology() {
    local expected=$EAC371_RELEASE_DIR/PRIVATE_FFMPEG_LINKS
    local actual link relative target
    [[ -f $expected && ! -L $expected ]] ||
        eac3_die 'DD+ 7.1 release lacks its private-library link manifest'
    actual=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-71-links.XXXXXX")
    while IFS= read -r -d '' link; do
        relative=${link#"$EAC371_RELEASE_DIR/"}
        target=$(readlink "$link") || {
            rm -f "$actual"
            eac3_die "cannot read private-library symlink: $relative"
        }
        [[ $relative == lib/private-ffmpeg/* &&
           $target =~ ^[0-9A-Za-z][0-9A-Za-z._+-]*$ &&
           -e $(dirname "$link")/$target ]] || {
            rm -f "$actual"
            eac3_die "unsafe or dangling private-library symlink: $relative"
        }
        printf '%s -> %s\n' "$relative" "$target"
    done < <(find "$EAC371_RELEASE_DIR/lib/private-ffmpeg" -type l -print0) |
        sort >"$actual"
    if ! cmp "$expected" "$actual" >/dev/null; then
        rm -f "$actual"
        eac3_die 'DD+ 7.1 private-library symlink topology changed'
    fi
    rm -f "$actual"
}

eac371_verify_candidate() {
    local manifest expected manifest_relative relative actual seen release_file
    local required_plugin=lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so
    local required_profile=deploy/templates/hdmi-eac3-71.conf
    local required_alsa=deploy/templates/asoundrc.7.1.block.in
    local required_wp=deploy/templates/99-steamos-eac3-71.conf.in
    local required_release_manifest=manifest.env
    local required_links=PRIVATE_FFMPEG_LINKS
    local release_version candidate_plugin_sha line candidate_target candidate_leaf

    [[ -L $EAC371_CANDIDATE ]] || eac3_die 'no staged DD+ 7.1 candidate exists'
    candidate_target=$(readlink "$EAC371_CANDIDATE")
    if [[ $candidate_target =~ ^releases/[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
        EAC371_RELEASE_DIR=$EAC371_BASE/$candidate_target
    elif [[ $candidate_target == "$EAC371_BASE/releases/"* ]]; then
        candidate_leaf=${candidate_target#"$EAC371_BASE/releases/"}
        [[ $candidate_leaf =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] ||
            eac3_die 'absolute candidate target is not one managed release leaf'
        EAC371_RELEASE_DIR=$EAC371_BASE/releases/$candidate_leaf
    else
        eac3_die 'candidate points outside the managed 7.1 release tree'
    fi
    [[ -d $EAC371_RELEASE_DIR && ! -L $EAC371_RELEASE_DIR ]] ||
        eac3_die 'candidate release is not a real directory'
    manifest=$EAC371_RELEASE_DIR/SHA256SUMS
    [[ -f $manifest && ! -L $manifest ]] ||
        eac3_die 'candidate has no regular SHA256SUMS manifest'
    seen=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-71-seen.XXXXXX")
    while read -r expected manifest_relative extra; do
        relative=${manifest_relative#./}
        [[ $manifest_relative == "$relative" || $manifest_relative == "./$relative" ]] || {
            rm -f "$seen"
            eac3_die 'candidate checksum path has a non-canonical prefix'
        }
        [[ -z ${extra:-} && $expected =~ ^[0-9a-fA-F]{64}$ &&
           $relative =~ ^[0-9A-Za-z._/-]+$ ]] || {
            rm -f "$seen"
            eac3_die 'candidate checksum manifest has unsafe syntax'
        }
        case /$relative/ in
            */../*|*/./*|*//* )
                rm -f "$seen"
                eac3_die 'candidate checksum path escapes or aliases its release'
                ;;
        esac
        grep -Fxq "$relative" "$seen" && {
            rm -f "$seen"
            eac3_die "duplicate candidate checksum path: $relative"
        }
        printf '%s\n' "$relative" >>"$seen"
        [[ -f $EAC371_RELEASE_DIR/$relative && ! -L $EAC371_RELEASE_DIR/$relative ]] || {
            rm -f "$seen"
            eac3_die "candidate manifest path is not a regular file: $relative"
        }
        actual=$(eac3_sha256 "$EAC371_RELEASE_DIR/$relative")
        [[ $actual == "$expected" ]] || {
            rm -f "$seen"
            eac3_die "candidate checksum mismatch: $relative"
        }
    done <"$manifest"
    [[ -s $seen ]] || { rm -f "$seen"; eac3_die 'candidate checksum manifest is empty'; }
    for relative in "$required_plugin" "$required_profile" "$required_alsa" \
        "$required_wp" "$required_release_manifest" "$required_links"; do
        grep -Fxq "$relative" "$seen" || {
            rm -f "$seen"
            eac3_die "candidate manifest is missing $relative"
        }
    done
    while IFS= read -r -d '' release_file; do
        relative=${release_file#"$EAC371_RELEASE_DIR/"}
        grep -Fxq "$relative" "$seen" || {
            rm -f "$seen"
            eac3_die "candidate release file is not checksummed: $relative"
        }
    done < <(find "$EAC371_RELEASE_DIR" -type f ! -path "$manifest" -print0)
    rm -f "$seen"
    EAC371_PLUGIN_PATH=$EAC371_RELEASE_DIR/$required_plugin
    EAC371_PROFILE_TEMPLATE=$EAC371_RELEASE_DIR/$required_profile
    EAC371_ALSA_TEMPLATE=$EAC371_RELEASE_DIR/$required_alsa
    EAC371_WP_TEMPLATE=$EAC371_RELEASE_DIR/$required_wp
    EAC371_MANIFEST_SHA256=$(eac3_sha256 "$manifest")
    EAC371_RELEASE_MANIFEST=$EAC371_RELEASE_DIR/$required_release_manifest
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[A-Z0-9_]+=[A-Za-z0-9_./:+-]+$ ]] ||
            eac3_die 'candidate release manifest contains unsafe syntax'
    done <"$EAC371_RELEASE_MANIFEST"
    release_version=${EAC371_RELEASE_DIR##*/}
    [[ $(awk -F= '$1 == "RELEASE_VERSION" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST") == "$release_version" ]] ||
        eac3_die 'candidate release manifest version mismatch'
    [[ $(awk -F= '$1 == "PLUGIN_RELATIVE_PATH" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST") == "$required_plugin" ]] ||
        eac3_die 'candidate release manifest plugin path mismatch'
    candidate_plugin_sha=$(awk -F= '$1 == "PLUGIN_SHA256" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST")
    [[ $candidate_plugin_sha == "$(eac3_sha256 "$EAC371_PLUGIN_PATH")" ]] ||
        eac3_die 'candidate plugin does not match its release manifest'
    [[ $(awk -F= '$1 == "PROFILE_ID" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST") == "$EAC371_PROFILE_ID" ]] ||
        eac3_die 'candidate release manifest profile ID mismatch'
    [[ $(awk -F= '$1 == "INDEPENDENT_BITRATE_KBPS" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST") == 768 ]] ||
        eac3_die 'candidate independent bitrate mismatch'
    [[ $(awk -F= '$1 == "DEPENDENT_BITRATE_KBPS" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST") == 512 ]] ||
        eac3_die 'candidate dependent bitrate mismatch'
    [[ $(awk -F= '$1 == "DEPENDENT_CHANMAP" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST") == 0x1A00 ]] ||
        eac3_die 'candidate dependent chanmap mismatch'
    EAC371_RELEASE_VERSION=$release_version
    EAC371_BUILD_SUFFIX=$(awk -F= '$1 == "BUILD_SUFFIX" { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$EAC371_RELEASE_MANIFEST")
    [[ $EAC371_BUILD_SUFFIX == -steamos-eac3-7_1 ]] ||
        eac3_die 'candidate private FFmpeg suffix mismatch'
    eac371_verify_private_link_topology
}

eac371_extract_block() {
    local source=$1 destination=$2
    awk -v begin="$EAC371_MANAGED_BEGIN" -v end="$EAC371_MANAGED_END" '
        $0 == begin { if (inside || seen) exit 20; inside = 1; seen = 1 }
        inside { print }
        $0 == end && inside { inside = 0 }
        END { if (!seen || inside) exit 21 }
    ' "$source" >"$destination"
}

eac371_marker_count() {
    awk -v marker="$1" '$0 == marker { count++ } END { print count + 0 }' "$2"
}

eac371_preflight_absent_block() {
    local begin_count end_count
    begin_count=$(eac371_marker_count "$EAC371_MANAGED_BEGIN" "$ASOUNDRC")
    end_count=$(eac371_marker_count "$EAC371_MANAGED_END" "$ASOUNDRC")
    [[ $begin_count -eq 0 && $end_count -eq 0 ]] ||
        eac3_die 'DD+ 7.1 ALSA markers already exist or are malformed'
    if grep -Eq '^[[:space:]]*(pcm_type\.steamos_eac3_7_1_impl|pcm\.steamos_eac3_7_1)([[:space:]]|\{)' "$ASOUNDRC"; then
        eac3_die 'unmanaged DD+ 7.1 ALSA definitions already exist'
    fi
}

eac371_atomic_replace() {
    local source=$1 destination=$2 expected_sha=$3
    local current_sha directory temp
    [[ -f $destination && ! -L $destination ]] ||
        eac3_die "transaction target is not a regular file: $destination"
    current_sha=$(eac3_sha256 "$destination")
    [[ $current_sha == "$expected_sha" ]] ||
        eac3_die "transaction target changed: $destination"
    directory=$(dirname "$destination")
    temp=$(mktemp "$directory/.steamos-eac3-71.XXXXXX")
    cp "$source" "$temp"
    chmod 0644 "$temp"
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        sync -f "$temp"
    fi
    mv "$temp" "$destination"
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        sync -f "$directory"
    fi
}

eac371_preflight_restore_transaction_file() {
    local source=$1 destination=$2 rollback_sha=$3 transaction_sha=$4
    local current_sha
    if [[ ! -f $source || -L $source ||
          $(eac3_sha256 "$source") != "$rollback_sha" ]]; then
        eac3_note "WARNING: transaction rollback source is invalid: $source"
        return 1
    fi
    if [[ ! -f $destination || -L $destination ]]; then
        eac3_note "WARNING: transaction destination is not a regular file: $destination"
        return 1
    fi
    current_sha=$(eac3_sha256 "$destination")
    if [[ $current_sha != "$rollback_sha" && $current_sha != "$transaction_sha" ]]; then
        eac3_note "WARNING: transaction destination has an unknown checksum: $destination"
        return 1
    fi
}

eac371_try_restore_transaction_file() {
    local source=$1 destination=$2 rollback_sha=$3 transaction_sha=$4
    local current_sha directory temp
    eac371_preflight_restore_transaction_file \
        "$source" "$destination" "$rollback_sha" "$transaction_sha" || return 1
    current_sha=$(eac3_sha256 "$destination")
    [[ $current_sha == "$rollback_sha" ]] && return 0
    directory=$(dirname "$destination")
    temp=$(mktemp "$directory/.steamos-eac3-71-recover.XXXXXX") || return 1
    if ! cp "$source" "$temp" || ! chmod 0644 "$temp"; then
        rm -f "$temp"
        eac3_note "WARNING: could not restore transaction destination: $destination"
        return 1
    fi
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]] && ! sync -f "$temp"; then
        rm -f "$temp"
        eac3_note "WARNING: could not make rollback image durable: $destination"
        return 1
    fi
    if ! mv "$temp" "$destination"; then
        rm -f "$temp"
        eac3_note "WARNING: could not restore transaction destination: $destination"
        return 1
    fi
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]] && ! sync -f "$directory"; then
        eac3_note "WARNING: could not make restored transaction destination durable: $destination"
        return 1
    fi
    [[ -f $destination && ! -L $destination &&
       $(eac3_sha256 "$destination") == "$rollback_sha" ]]
}

eac371_try_restore_journal_files() {
    local failed=0
    eac371_preflight_restore_transaction_file \
        "$ASOUNDRC_ROLLBACK_SOURCE" "$ASOUNDRC_DEST" \
        "$ASOUNDRC_ROLLBACK_SHA256" "$ASOUNDRC_TRANSACTION_SHA256" || failed=1
    eac371_preflight_restore_transaction_file \
        "$WIREPLUMBER_ROLLBACK_SOURCE" "$WIREPLUMBER_DEST" \
        "$WIREPLUMBER_ROLLBACK_SHA256" "$WIREPLUMBER_TRANSACTION_SHA256" || failed=1
    [[ $failed -eq 0 ]] || return 1
    eac371_try_restore_transaction_file \
        "$ASOUNDRC_ROLLBACK_SOURCE" "$ASOUNDRC_DEST" \
        "$ASOUNDRC_ROLLBACK_SHA256" "$ASOUNDRC_TRANSACTION_SHA256" || failed=1
    eac371_try_restore_transaction_file \
        "$WIREPLUMBER_ROLLBACK_SOURCE" "$WIREPLUMBER_DEST" \
        "$WIREPLUMBER_ROLLBACK_SHA256" "$WIREPLUMBER_TRANSACTION_SHA256" || failed=1
    [[ $failed -eq 0 ]]
}

eac371_clear_journal() {
    [[ -f $EAC371_JOURNAL && ! -L $EAC371_JOURNAL ]] || {
        eac3_note 'WARNING: refusing to clear a non-regular DD+ 7.1 journal'
        return 1
    }
    rm -f "$EAC371_JOURNAL"
    [[ ! -e $EAC371_JOURNAL && ! -L $EAC371_JOURNAL ]] || return 1
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        sync -f "$EAC371_STATE_DIR" || return 1
    fi
}

eac371_audit_loader_resolution() {
    local elf=$1 output needed resolved canonical found_codec=0 found_util=0
    output=$(env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT ldd -- "$elf") ||
        eac3_die "DD+ 7.1 loader resolution failed: $elf"
    grep -F 'not found' <<<"$output" >/dev/null &&
        eac3_die "DD+ 7.1 loader dependency is unresolved: $elf"
    while IFS=$'\t' read -r needed resolved; do
        [[ -n $needed ]] || continue
        case $needed in
            libav*"$EAC371_BUILD_SUFFIX".so*|libsw*"$EAC371_BUILD_SUFFIX".so*)
                [[ -n $resolved ]] || eac3_die "private dependency did not resolve: $needed"
                canonical=$(readlink -f -- "$resolved") ||
                    eac3_die "private dependency cannot be canonicalized: $needed"
                [[ $canonical == "$EAC371_RELEASE_DIR/lib/private-ffmpeg/"* ]] ||
                    eac3_die "private dependency resolved outside its release: $needed"
                [[ $needed == libavcodec* ]] && found_codec=1
                [[ $needed == libavutil* ]] && found_util=1
                ;;
            libav*.so*|libsw*.so*)
                eac3_die "DD+ 7.1 ELF resolves an unsuffixed FFmpeg dependency: $needed"
                ;;
        esac
    done < <(awk '
        $1 ~ /^lib(av|sw).*\.so/ {
            if ($2 == "=>") print $1 "\t" $3
            else print $1 "\t"
        }
    ' <<<"$output")
    [[ $found_codec -eq 1 && $found_util -eq 1 ]] ||
        eac3_die "DD+ 7.1 ELF lacks its private codec/util runtime: $elf"
}

eac371_audit_candidate_runtime() {
    local selftest=$EAC371_RELEASE_DIR/bin/pcm-eac3-71-selftest
    local dynamic runpath version_info
    [[ ${EAC3_TEST_MODE:-0} != 1 ]] || return 0
    for tool in file readelf ldd readlink; do
        command -v "$tool" >/dev/null 2>&1 || eac3_die "$tool is required for DD+ 7.1 activation"
    done
    for elf in "$EAC371_PLUGIN_PATH" "$selftest"; do
        [[ -f $elf && ! -L $elf ]] || eac3_die "required DD+ 7.1 ELF is missing: $elf"
        file -b -- "$elf" | grep -F 'ELF 64-bit LSB' >/dev/null ||
            eac3_die "required DD+ 7.1 file is not a 64-bit ELF: $elf"
        dynamic=$(readelf -dW "$elf") || eac3_die "cannot audit DD+ 7.1 ELF: $elf"
        grep -E '\(RPATH\)' <<<"$dynamic" >/dev/null &&
            eac3_die "DD+ 7.1 ELF contains forbidden RPATH: $elf"
        runpath=$(sed -n 's/.*RUNPATH.*\[\([^]]*\)\].*/\1/p' <<<"$dynamic")
        if [[ $elf == "$EAC371_PLUGIN_PATH" ]]; then
            [[ $runpath == '$ORIGIN/../private-ffmpeg' ]] ||
                eac3_die 'DD+ 7.1 plugin RUNPATH is not private and origin-relative'
            grep -F "Shared library: [libavcodec${EAC371_BUILD_SUFFIX}.so." <<<"$dynamic" >/dev/null ||
                eac3_die 'DD+ 7.1 plugin lacks private libavcodec NEEDED'
            grep -F "Shared library: [libavutil${EAC371_BUILD_SUFFIX}.so." <<<"$dynamic" >/dev/null ||
                eac3_die 'DD+ 7.1 plugin lacks private libavutil NEEDED'
            readelf -Ws "$elf" | grep -F '_snd_pcm_steamos_eac3_7_1_open' >/dev/null ||
                eac3_die 'DD+ 7.1 plugin lacks its ALSA entrypoint'
        else
            [[ $runpath == '$ORIGIN/../lib/private-ffmpeg' ]] ||
                eac3_die 'DD+ 7.1 self-test RUNPATH is not private and origin-relative'
        fi
        version_info=$(readelf --version-info "$elf") ||
            eac3_die "cannot audit DD+ 7.1 symbol versions: $elf"
        grep -Fq 'LIBAVCODEC_STEAMOS_EAC3_7_1_62' <<<"$version_info" ||
            eac3_die "DD+ 7.1 ELF lacks private libavcodec symbol requirements: $elf"
        grep -Fq 'LIBAVUTIL_STEAMOS_EAC3_7_1_60' <<<"$version_info" ||
            eac3_die "DD+ 7.1 ELF lacks private libavutil symbol requirements: $elf"
        if grep -Eq 'Name: (LIBAVCODEC_(61|62)|LIBAVUTIL_(59|60))([[:space:]]|$)' \
            <<<"$version_info"; then
            eac3_die "DD+ 7.1 ELF still requires a stock FFmpeg symbol namespace: $elf"
        fi
        eac371_audit_loader_resolution "$elf"
    done
    env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT "$selftest" >/dev/null ||
        eac3_die 'packaged DD+ 7.1 self-test failed during activation'
}

eac371_load_active_state() {
    local required=(
        ACTIVATED_AT ACTIVATION_DIR LEGACY_STATE_SHA256 LEGACY_RUNTIME_PROFILE_PATH
        RELEASE_VERSION RELEASE_DIR
        CANDIDATE_MANIFEST_SHA256 PLUGIN_PATH PLUGIN_SHA256 PROFILE_PATH
        PROFILE_SHA256 ALSA_BLOCK_PATH ALSA_BLOCK_SHA256 ASOUNDRC
        ASOUNDRC_BEFORE_SHA256 ASOUNDRC_ACTIVE_SHA256 ASOUNDRC_BACKUP
        WIREPLUMBER_CONFIG WIREPLUMBER_BEFORE_SHA256
        WIREPLUMBER_ACTIVE_SHA256 WIREPLUMBER_BACKUP PROFILE_ID SINK_NAME
        RELOAD_PERFORMED
    )
    local key
    [[ -r $EAC371_STATE ]] || eac3_die 'DD+ 7.1 is not activated'
    [[ -f $EAC371_STATE && ! -L $EAC371_STATE ]] ||
        eac3_die 'DD+ 7.1 active state is not a regular file'
    eac371_parse_active_state "$EAC371_STATE"
    for key in "${required[@]}"; do
        [[ -n ${!key:-} ]] || eac3_die "DD+ 7.1 state is missing $key"
    done
    for key in LEGACY_STATE_SHA256 CANDIDATE_MANIFEST_SHA256 PLUGIN_SHA256 \
        PROFILE_SHA256 ALSA_BLOCK_SHA256 ASOUNDRC_BEFORE_SHA256 \
        ASOUNDRC_ACTIVE_SHA256 WIREPLUMBER_BEFORE_SHA256 \
        WIREPLUMBER_ACTIVE_SHA256; do
        [[ ${!key} =~ ^[0-9a-f]{64}$ ]] ||
            eac3_die "DD+ 7.1 state has invalid digest $key"
    done
    [[ $PROFILE_ID == "$EAC371_PROFILE_ID" && $SINK_NAME == "$EAC371_SINK_NAME" ]] ||
        eac3_die 'DD+ 7.1 state identity changed'
    [[ $LEGACY_RUNTIME_PROFILE_PATH == \
       "$EAC371_TARGET_HOME/.local/share/steamos-eac3/current/share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf" ]] ||
        eac3_die 'DD+ 7.1 state legacy runtime profile path changed'
    [[ $ASOUNDRC == "$EAC371_TARGET_HOME/.asoundrc" ]] ||
        eac3_die 'DD+ 7.1 state ALSA path is unexpected'
    [[ $WIREPLUMBER_CONFIG == "$EAC371_TARGET_HOME/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" ]] ||
        eac3_die 'DD+ 7.1 state WirePlumber path is unexpected'
    [[ $ACTIVATED_AT =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+$ &&
       $ACTIVATION_DIR == "$EAC371_STATE_DIR/activations/$ACTIVATED_AT" ]] ||
        eac3_die 'DD+ 7.1 activation directory is outside its direct state path'
    [[ -d $ACTIVATION_DIR && ! -L $ACTIVATION_DIR ]] ||
        eac3_die 'DD+ 7.1 activation directory changed'
    eac3_validate_version "$RELEASE_VERSION"
    [[ $RELEASE_DIR == "$EAC371_BASE/releases/$RELEASE_VERSION" ]] ||
        eac3_die 'DD+ 7.1 release directory is outside its direct managed path'
    [[ -d $RELEASE_DIR && ! -L $RELEASE_DIR ]] ||
        eac3_die 'DD+ 7.1 release directory changed'
    [[ $PLUGIN_PATH == "$RELEASE_DIR/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so" ]] ||
        eac3_die 'DD+ 7.1 plugin path is outside its release'
    [[ $PROFILE_PATH == "$ACTIVATION_DIR/hdmi-eac3-71.conf" &&
       $ALSA_BLOCK_PATH == "$ACTIVATION_DIR/asoundrc.7.1.block" &&
       $ASOUNDRC_BACKUP == "$ACTIVATION_DIR/asoundrc.before" &&
       $WIREPLUMBER_BACKUP == "$ACTIVATION_DIR/99-steamos-eac3.conf.before" ]] ||
        eac3_die 'DD+ 7.1 rendered or rollback path is outside its activation directory'
    [[ $RELOAD_PERFORMED == 0 || $RELOAD_PERFORMED == 1 ]] ||
        eac3_die 'DD+ 7.1 reload state is invalid'
}

eac371_verify_active_files() {
    local block manifest expected manifest_relative relative actual extra seen release_file
    [[ $(eac3_sha256 "$EAC371_LEGACY_STATE") == "$LEGACY_STATE_SHA256" ]] ||
        eac3_die 'legacy install state changed while DD+ 7.1 was active'
    [[ -f $PLUGIN_PATH && ! -L $PLUGIN_PATH &&
       $(eac3_sha256 "$PLUGIN_PATH") == "$PLUGIN_SHA256" ]] ||
        eac3_die 'active DD+ 7.1 plugin changed'
    manifest=$RELEASE_DIR/SHA256SUMS
    [[ -f $manifest && ! -L $manifest &&
       $(eac3_sha256 "$manifest") == "$CANDIDATE_MANIFEST_SHA256" ]] ||
        eac3_die 'active DD+ 7.1 release checksum manifest changed'
    seen=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-71-active-seen.XXXXXX")
    while read -r expected manifest_relative extra; do
        relative=${manifest_relative#./}
        if [[ ! ($manifest_relative == "$relative" ||
                  $manifest_relative == "./$relative") ||
              -n ${extra:-} || ! $expected =~ ^[0-9a-fA-F]{64}$ ||
              ! $relative =~ ^[0-9A-Za-z._/-]+$ ]]; then
            rm -f "$seen"
            eac3_die 'active DD+ 7.1 checksum manifest has unsafe syntax'
        fi
        case /$relative/ in
            */../*|*/./*|*//* )
                rm -f "$seen"
                eac3_die 'active DD+ 7.1 checksum path is unsafe'
                ;;
        esac
        grep -Fxq "$relative" "$seen" && {
            rm -f "$seen"
            eac3_die "duplicate active DD+ 7.1 checksum path: $relative"
        }
        printf '%s\n' "$relative" >>"$seen"
        [[ -f $RELEASE_DIR/$relative && ! -L $RELEASE_DIR/$relative ]] || {
            rm -f "$seen"
            eac3_die "active DD+ 7.1 release file is missing: $relative"
        }
        actual=$(eac3_sha256 "$RELEASE_DIR/$relative")
        [[ $actual == "$expected" ]] || {
            rm -f "$seen"
            eac3_die "active DD+ 7.1 release file changed: $relative"
        }
    done <"$manifest"
    while IFS= read -r -d '' release_file; do
        relative=${release_file#"$RELEASE_DIR/"}
        grep -Fxq "$relative" "$seen" || {
            rm -f "$seen"
            eac3_die "active DD+ 7.1 release file is not checksummed: $relative"
        }
    done < <(find "$RELEASE_DIR" -type f ! -path "$manifest" -print0)
    rm -f "$seen"
    EAC371_RELEASE_DIR=$RELEASE_DIR
    eac371_verify_private_link_topology
    [[ -f $PROFILE_PATH && ! -L $PROFILE_PATH &&
       $(eac3_sha256 "$PROFILE_PATH") == "$PROFILE_SHA256" ]] ||
        eac3_die 'active DD+ 7.1 profile changed'
    [[ -f $ALSA_BLOCK_PATH && ! -L $ALSA_BLOCK_PATH &&
       $(eac3_sha256 "$ALSA_BLOCK_PATH") == "$ALSA_BLOCK_SHA256" ]] ||
        eac3_die 'active DD+ 7.1 rendered ALSA block changed'
    [[ -f $ASOUNDRC && ! -L $ASOUNDRC &&
       $(eac3_sha256 "$ASOUNDRC") == "$ASOUNDRC_ACTIVE_SHA256" ]] ||
        eac3_die 'active ALSA configuration changed'
    [[ -f $WIREPLUMBER_CONFIG && ! -L $WIREPLUMBER_CONFIG &&
       $(eac3_sha256 "$WIREPLUMBER_CONFIG") == "$WIREPLUMBER_ACTIVE_SHA256" ]] ||
        eac3_die 'active WirePlumber configuration changed'
    [[ -f $ASOUNDRC_BACKUP && ! -L $ASOUNDRC_BACKUP &&
       $(eac3_sha256 "$ASOUNDRC_BACKUP") == "$ASOUNDRC_BEFORE_SHA256" ]] ||
        eac3_die 'DD+ 7.1 ALSA rollback backup changed'
    [[ -f $WIREPLUMBER_BACKUP && ! -L $WIREPLUMBER_BACKUP &&
       $(eac3_sha256 "$WIREPLUMBER_BACKUP") == "$WIREPLUMBER_BEFORE_SHA256" ]] ||
        eac3_die 'DD+ 7.1 WirePlumber rollback backup changed'
    block=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-71-block.XXXXXX")
    if ! eac371_extract_block "$ASOUNDRC" "$block" ||
       [[ $(eac3_sha256 "$block") != "$ALSA_BLOCK_SHA256" ]]; then
        rm -f "$block"
        eac3_die 'DD+ 7.1 ALSA managed block changed'
    fi
    rm -f "$block"
}

eac371_runtime_active_profile() {
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        cat "${EAC3_71_TEST_RUNTIME_DIR:?}/active_profile"
    else
        eac3_active_profile
    fi
}

eac371_runtime_default_sink() {
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        cat "${EAC3_71_TEST_RUNTIME_DIR:?}/default_sink"
    else
        eac3_default_sink
    fi
}

eac371_runtime_sink_exists() {
    local sink=$1
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        grep -Fxq "$sink" "${EAC3_71_TEST_RUNTIME_DIR:?}/sinks"
    else
        eac3_sink_exists "$sink"
    fi
}

eac371_verify_selected_runtime_details() {
    local expected_map='front-left,front-right,rear-left,rear-right,front-center,lfe,side-left,side-right'
    local details maps pid
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        details=$(cat "${EAC3_71_TEST_RUNTIME_DIR:?}/sink_details") || return 1
        maps=${EAC3_71_TEST_RUNTIME_DIR:?}/mapped_files
    else
        details=$(pactl list sinks | awk -v sink="$EAC371_SINK_NAME" '
            $1 == "Name:" {
                if (inside) exit
                inside = ($2 == sink)
            }
            inside { print }
        ') || return 1
        pid=$(systemctl --user show pipewire.service -p MainPID --value 2>/dev/null) || return 1
        [[ $pid =~ ^[1-9][0-9]*$ && -r /proc/$pid/maps ]] || return 1
        maps=/proc/$pid/maps
    fi
    grep -Fq "Name: $EAC371_SINK_NAME" <<<"$details" || return 1
    grep -Eq 'Sample Specification: .* 8ch 48000Hz$' <<<"$details" || return 1
    grep -Fq "Channel Map: $expected_map" <<<"$details" || return 1
    grep -Fq "$PLUGIN_PATH" "$maps" || return 1
    grep -F "$RELEASE_DIR/lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so" "$maps" >/dev/null || return 1
    grep -F "$RELEASE_DIR/lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so" "$maps" >/dev/null || return 1
    if awk -v suffix='steamos-eac3-7_1' -v prefix="$RELEASE_DIR/lib/private-ffmpeg/" '
        index($0, suffix) {
            path=$NF
            if (index(path, prefix) != 1) bad=1
        }
        END { exit !bad }
    ' "$maps"; then
        return 1
    fi
}

eac371_runtime_cards() {
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        cat "${EAC3_71_TEST_RUNTIME_DIR:?}/cards"
    else
        pactl list cards
    fi
}

eac371_target_card_block() {
    local cards=$1
    awk -v target="$TARGET_WIREPLUMBER_DEVICE_NAME" '
        $1 == "Name:" {
            if (in_target) exit
            in_target = ($2 == target)
            if (in_target) found = 1
        }
        in_target { print }
        END { if (!found) exit 1 }
    ' <<<"$cards"
}

eac371_cards_have_available_profile() {
    local cards=$1 profile=$2 label=$3 priority=$4
    local target_card

    target_card=$(eac371_target_card_block "$cards") || return 1
    awk -v profile="$profile" -v label="$label" -v priority="$priority" '
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            prefix = profile ": " label
            if (index(line, prefix) == 1 &&
                line ~ "priority: " priority "([,)]|$)" &&
                line ~ /available: yes([,)]|$)/)
                found = 1
        }
        END { exit !found }
    ' <<<"$target_card"
}

eac371_runtime_profile_set() {
    local cards target_card
    cards=$(eac371_runtime_cards) || return 1
    target_card=$(eac371_target_card_block "$cards") || return 1
    awk '
        /device.profile-set = / {
            line=$0
            sub(/^.*device.profile-set = "/, "", line)
            sub(/".*$/, "", line)
            print line
            exit
        }
    ' <<<"$target_card"
}

eac371_runtime_set_profile() {
    local profile=$1
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        [[ ${EAC3_71_TEST_FAIL_PROFILE:-} != "$profile" ]] || return 1
        printf '%s\n' "$profile" >"${EAC3_71_TEST_RUNTIME_DIR:?}/active_profile"
    else
        pactl set-card-profile "$TARGET_WIREPLUMBER_DEVICE_NAME" "$profile"
    fi
}

eac371_runtime_set_default() {
    local sink=$1
    eac371_runtime_sink_exists "$sink" || return 1
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        printf '%s\n' "$sink" >"${EAC3_71_TEST_RUNTIME_DIR:?}/default_sink"
    else
        pactl set-default-sink "$sink"
    fi
}

eac371_runtime_restart() {
    if [[ ${EAC3_TEST_MODE:-0} == 1 ]]; then
        local runtime=${EAC3_71_TEST_RUNTIME_DIR:?}
        local count=0 profile_set cards_temp
        [[ ${EAC3_71_TEST_FAIL_RESTART:-0} != 1 ]] || return 1
        [[ ! -f $runtime/restart_count ]] || count=$(cat "$runtime/restart_count")
        printf '%s\n' "$((count + 1))" >"$runtime/restart_count"
        profile_set=$(awk -F'"' '/device.profile-set = / { print $2; exit }' "$WIREPLUMBER_CONFIG")
        [[ -n $profile_set ]] || return 1
        if [[ -n ${EAC3_71_TEST_RUNTIME_PROFILE_SET_OVERRIDE:-} ]]; then
            profile_set=$EAC3_71_TEST_RUNTIME_PROFILE_SET_OVERRIDE
        fi
        printf '%s\n' "$profile_set" >"$runtime/profile_set"
        cards_temp=$(mktemp "$runtime/cards.XXXXXX")
        awk -v target="$TARGET_WIREPLUMBER_DEVICE_NAME" -v profile_set="$profile_set" '
            $1 == "Name:" { in_target = ($2 == target) }
            in_target && /device.profile-set = / {
                sub(/"[^"]*"/, "\"" profile_set "\"")
            }
            { print }
        ' "$runtime/cards" >"$cards_temp"
        mv "$cards_temp" "$runtime/cards"
        if [[ ${EAC3_71_TEST_FAIL_RESTART:-0} == partial-once &&
              ! -e $runtime/partial_restart_failed ]]; then
            : >"$runtime/partial_restart_failed"
            return 1
        fi
    else
        eac3_restart_audio_stack
    fi
}

eac371_wait_profile() {
    local profile=$1 sink=${2:-} i
    for i in {1..100}; do
        if [[ $(eac371_runtime_active_profile) == "$profile" ]] &&
           { [[ -z $sink ]] || eac371_runtime_sink_exists "$sink"; }; then
            return 0
        fi
        [[ ${EAC3_TEST_MODE:-0} == 1 ]] || sleep 0.1
    done
    return 1
}

eac371_restore_runtime_choice() {
    local profile=$1 default_sink=$2 sink=${3:-} expected_profile_set=${4:-}
    [[ $profile != NONE ]] || return 0
    [[ $default_sink != NONE ]] || default_sink=
    [[ $sink != NONE ]] || sink=
    [[ $expected_profile_set != NONE ]] || expected_profile_set=
    eac371_runtime_set_profile "$profile" || return 1
    eac371_wait_profile "$profile" "$sink" || return 1
    [[ -z $default_sink ]] || eac371_runtime_set_default "$default_sink" || return 1
    [[ $(eac371_runtime_active_profile) == "$profile" ]] || return 1
    [[ -z $sink ]] || eac371_runtime_sink_exists "$sink" || return 1
    [[ -z $default_sink ||
       $(eac371_runtime_default_sink) == "$default_sink" ]] || return 1
    [[ -z $expected_profile_set ||
       $(eac371_runtime_profile_set) == "$expected_profile_set" ]] || return 1
}
