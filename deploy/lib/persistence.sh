#!/usr/bin/env bash

# Fail-open boot recovery helpers for the user-local E-AC-3 integration.
# This file is sourced after common.sh, compatibility.env, compat.sh, and
# 71-common.sh. Boot callers catch every failure so stock WirePlumber is never
# prevented from starting.

eac3_persistence_note() {
    printf 'steamos-eac3 persistence: %s\n' "$*" >&2
}

eac3_persistence_init_paths() {
    EAC3_PERSISTENCE_HOME=${EAC3_HOME:-${HOME:?HOME is not set}}
    eac3_validate_home "$EAC3_PERSISTENCE_HOME"
    [[ $EAC3_PERSISTENCE_HOME != / ]] || return 1

    EAC3_PERSISTENCE_LEGACY_STATE_DIR=${EAC3_STATE_DIR:-$EAC3_PERSISTENCE_HOME/.local/state/steamos-eac3}
    EAC3_PERSISTENCE_ACTIVE_STATE_DIR=${EAC3_71_STATE_DIR:-$EAC3_PERSISTENCE_HOME/.local/state/steamos-eac3-71}
    EAC3_PERSISTENCE_ACTIVE_STATE=$EAC3_PERSISTENCE_ACTIVE_STATE_DIR/active.env
    EAC3_PERSISTENCE_LEGACY_STATE=$EAC3_PERSISTENCE_LEGACY_STATE_DIR/install.env
    EAC3_PERSISTENCE_LOCK=$EAC3_PERSISTENCE_LEGACY_STATE_DIR/persistence.lock
    EAC3_PERSISTENCE_RECORD=$EAC3_PERSISTENCE_LEGACY_STATE_DIR/persistence-quarantine.env
    EAC3_PERSISTENCE_SOURCE=$EAC3_PERSISTENCE_HOME/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf
    EAC3_PERSISTENCE_QUARANTINE=$EAC3_PERSISTENCE_SOURCE.steamos-eac3-quarantined

    mkdir -p "$EAC3_PERSISTENCE_LEGACY_STATE_DIR" "$EAC3_PERSISTENCE_ACTIVE_STATE_DIR"
    [[ -d $EAC3_PERSISTENCE_LEGACY_STATE_DIR &&
       ! -L $EAC3_PERSISTENCE_LEGACY_STATE_DIR &&
       -d $EAC3_PERSISTENCE_ACTIVE_STATE_DIR &&
       ! -L $EAC3_PERSISTENCE_ACTIVE_STATE_DIR ]] || return 1
}

eac3_persistence_state_value() {
    local key=$1 state=$2
    awk -F= -v key="$key" '
        $1 == key { count++; value=substr($0, length(key) + 2) }
        END { if (count != 1 || value == "") exit 1; print value }
    ' "$state"
}

eac3_persistence_validate_record() {
    local record=$1 line key value seen='|'
    local required=(
        VERSION STATUS SOURCE DESTINATION OBSERVED_SHA256
        EXPECTED_OWNER_SHA256 OWNER_STATE OWNER_STATE_SHA256
        TIMESTAMP DRIFT_REASON
    )
    [[ -f $record && ! -L $record ]] || return 1
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line == *=* ]] || return 1
        key=${line%%=*}
        value=${line#*=}
        [[ $key =~ ^[A-Z0-9_]+$ &&
           $value =~ ^[0-9A-Za-z_./:+-]+$ &&
           $seen != *"|$key|"* ]] || return 1
        seen+="$key|"
        case $key in
            VERSION|STATUS|SOURCE|DESTINATION|OBSERVED_SHA256|\
            EXPECTED_OWNER_SHA256|OWNER_STATE|OWNER_STATE_SHA256|\
            TIMESTAMP|DRIFT_REASON) ;;
            *) return 1 ;;
        esac
    done <"$record"
    for key in "${required[@]}"; do
        value=$(eac3_persistence_state_value "$key" "$record") || return 1
        printf -v "EAC3_PERSISTENCE_RECORD_$key" '%s' "$value"
    done
    [[ $EAC3_PERSISTENCE_RECORD_VERSION == 1 &&
       ($EAC3_PERSISTENCE_RECORD_STATUS == prepared ||
        $EAC3_PERSISTENCE_RECORD_STATUS == committed ||
        $EAC3_PERSISTENCE_RECORD_STATUS == restore-prepared) &&
       $EAC3_PERSISTENCE_RECORD_SOURCE == "$EAC3_PERSISTENCE_SOURCE" &&
       $EAC3_PERSISTENCE_RECORD_DESTINATION == "$EAC3_PERSISTENCE_QUARANTINE" &&
       $EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256 =~ ^[0-9a-f]{64}$ &&
       $EAC3_PERSISTENCE_RECORD_EXPECTED_OWNER_SHA256 =~ ^[0-9a-f]{64}$ &&
       $EAC3_PERSISTENCE_RECORD_OWNER_STATE_SHA256 =~ ^[0-9a-f]{64}$ &&
       $EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256 == "$EAC3_PERSISTENCE_RECORD_EXPECTED_OWNER_SHA256" &&
       $EAC3_PERSISTENCE_RECORD_TIMESTAMP =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+$ &&
       $EAC3_PERSISTENCE_RECORD_DRIFT_REASON == static_compatibility_failed ]]
}

eac3_persistence_write_record() {
    local status=$1 source_sha=$2 owner_sha=$3 owner_state=$4 owner_state_sha=$5
    local timestamp=${6:-$(date -u +%Y%m%dT%H%M%SZ)-$$}
    local temp
    temp=$(mktemp "$EAC3_PERSISTENCE_LEGACY_STATE_DIR/.persistence-quarantine.XXXXXX") || return 1
    {
        printf '%s\n' \
            'VERSION=1' \
            "STATUS=$status" \
            "SOURCE=$EAC3_PERSISTENCE_SOURCE" \
            "DESTINATION=$EAC3_PERSISTENCE_QUARANTINE" \
            "OBSERVED_SHA256=$source_sha" \
            "EXPECTED_OWNER_SHA256=$owner_sha" \
            "OWNER_STATE=$owner_state" \
            "OWNER_STATE_SHA256=$owner_state_sha" \
            "TIMESTAMP=$timestamp" \
            'DRIFT_REASON=static_compatibility_failed'
    } >"$temp" || { rm -f "$temp"; return 1; }
    chmod 0600 "$temp" || { rm -f "$temp"; return 1; }
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        sync -f "$temp" || { rm -f "$temp"; return 1; }
    fi
    mv "$temp" "$EAC3_PERSISTENCE_RECORD" || { rm -f "$temp"; return 1; }
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        sync -f "$EAC3_PERSISTENCE_LEGACY_STATE_DIR" || return 1
    fi
}

eac3_persistence_owner_identity() {
    local state expected path profile
    if [[ -e $EAC3_PERSISTENCE_ACTIVE_STATE || -L $EAC3_PERSISTENCE_ACTIVE_STATE ]]; then
        state=$EAC3_PERSISTENCE_ACTIVE_STATE
        [[ -f $state && ! -L $state ]] || return 1
        expected=$(eac3_persistence_state_value WIREPLUMBER_ACTIVE_SHA256 "$state") || return 1
        path=$(eac3_persistence_state_value WIREPLUMBER_CONFIG "$state") || return 1
        profile=$(eac3_persistence_state_value PROFILE_ID "$state") || return 1
        [[ $profile == "$EAC371_PROFILE_ID" ]] || return 1
    else
        state=$EAC3_PERSISTENCE_LEGACY_STATE
        [[ -f $state && ! -L $state ]] || return 1
        expected=$(eac3_persistence_state_value WIREPLUMBER_CONFIG_SHA256 "$state") || return 1
        path=$(eac3_persistence_state_value WIREPLUMBER_CONFIG "$state") || return 1
        profile=$(eac3_persistence_state_value PROFILE_ID "$state") || return 1
        [[ $profile == "$EAC3_PROFILE_ID" ]] || return 1
    fi
    [[ $path == "$EAC3_PERSISTENCE_SOURCE" && $expected =~ ^[0-9a-f]{64}$ ]] || return 1
    EAC3_PERSISTENCE_OWNER_STATE=$state
    EAC3_PERSISTENCE_OWNER_STATE_SHA=$(eac3_sha256 "$state") || return 1
    EAC3_PERSISTENCE_EXPECTED_SHA=$expected
}

eac3_persistence_lock_nonblocking() {
    # Match the established transaction order: legacy install, 7.1
    # activation, then persistence. Every acquisition is nonblocking.
    eac371_open_lock "$EAC3_PERSISTENCE_LEGACY_STATE_DIR/install.lock" 8 || return 1
    flock -n 8 || return 1
    eac371_open_lock "$EAC3_PERSISTENCE_ACTIVE_STATE_DIR/activation.lock" 9 || return 1
    flock -n 9 || return 1
    if [[ -e $EAC3_PERSISTENCE_LOCK || -L $EAC3_PERSISTENCE_LOCK ]]; then
        [[ -f $EAC3_PERSISTENCE_LOCK && ! -L $EAC3_PERSISTENCE_LOCK ]] || return 1
    else
        (umask 077; set -o noclobber; : >"$EAC3_PERSISTENCE_LOCK") 2>/dev/null || true
        [[ -f $EAC3_PERSISTENCE_LOCK && ! -L $EAC3_PERSISTENCE_LOCK ]] || return 1
    fi
    command -v flock >/dev/null 2>&1 || return 1
    exec 7<>"$EAC3_PERSISTENCE_LOCK"
    flock -n 7
}

eac3_persistence_archive_restored_record() {
    local archive
    archive="$EAC3_PERSISTENCE_LEGACY_STATE_DIR/persistence-quarantine-restored-$EAC3_PERSISTENCE_RECORD_TIMESTAMP.env"
    [[ ! -e $archive && ! -L $archive ]] || return 1
    mv "$EAC3_PERSISTENCE_RECORD" "$archive" || return 1
    [[ ${EAC3_TEST_MODE:-0} == 1 ]] || sync -f "$EAC3_PERSISTENCE_LEGACY_STATE_DIR" || return 1
}

eac3_persistence_reconcile_quarantine() {
    local source_exists=0 destination_exists=0 observed
    [[ -e $EAC3_PERSISTENCE_RECORD || -L $EAC3_PERSISTENCE_RECORD ]] || return 0
    eac3_persistence_validate_record "$EAC3_PERSISTENCE_RECORD" || return 1
    [[ -f $EAC3_PERSISTENCE_RECORD_OWNER_STATE &&
       ! -L $EAC3_PERSISTENCE_RECORD_OWNER_STATE &&
       $(eac3_sha256 "$EAC3_PERSISTENCE_RECORD_OWNER_STATE") == "$EAC3_PERSISTENCE_RECORD_OWNER_STATE_SHA256" ]] || return 1
    [[ -f $EAC3_PERSISTENCE_SOURCE && ! -L $EAC3_PERSISTENCE_SOURCE ]] && source_exists=1
    [[ -f $EAC3_PERSISTENCE_QUARANTINE && ! -L $EAC3_PERSISTENCE_QUARANTINE ]] && destination_exists=1

    if [[ $EAC3_PERSISTENCE_RECORD_STATUS == restore-prepared ]]; then
        if ! eac3_check_static_compatibility >/dev/null 2>&1; then
            if [[ $source_exists == 1 && $destination_exists == 0 &&
                  $(eac3_sha256 "$EAC3_PERSISTENCE_SOURCE") == "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" ]]; then
                mv "$EAC3_PERSISTENCE_SOURCE" "$EAC3_PERSISTENCE_QUARANTINE" || return 1
                [[ ${EAC3_TEST_MODE:-0} == 1 ]] || sync -f "$(dirname "$EAC3_PERSISTENCE_SOURCE")" || return 1
            elif [[ $source_exists == 0 && $destination_exists == 1 &&
                    $(eac3_sha256 "$EAC3_PERSISTENCE_QUARANTINE") == "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" ]]; then
                :
            else
                return 1
            fi
            eac3_persistence_write_record committed \
                "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" \
                "$EAC3_PERSISTENCE_RECORD_EXPECTED_OWNER_SHA256" \
                "$EAC3_PERSISTENCE_RECORD_OWNER_STATE" \
                "$EAC3_PERSISTENCE_RECORD_OWNER_STATE_SHA256" \
                "$EAC3_PERSISTENCE_RECORD_TIMESTAMP" || return 1
            return 10
        fi
        if [[ $source_exists == 0 && $destination_exists == 1 ]]; then
            [[ $(eac3_sha256 "$EAC3_PERSISTENCE_QUARANTINE") == "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" ]] || return 1
            mv "$EAC3_PERSISTENCE_QUARANTINE" "$EAC3_PERSISTENCE_SOURCE" || return 1
        elif [[ $source_exists == 1 && $destination_exists == 0 ]]; then
            [[ $(eac3_sha256 "$EAC3_PERSISTENCE_SOURCE") == "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" ]] || return 1
        else
            return 1
        fi
        [[ ${EAC3_TEST_MODE:-0} == 1 ]] || sync -f "$(dirname "$EAC3_PERSISTENCE_SOURCE")" || return 1
        eac3_persistence_archive_restored_record || return 1
        return 0
    elif [[ $EAC3_PERSISTENCE_RECORD_STATUS == committed ]]; then
        [[ $source_exists == 0 && $destination_exists == 1 &&
           $(eac3_sha256 "$EAC3_PERSISTENCE_QUARANTINE") == "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" ]] || return 1
        return 10
    fi
    if [[ $source_exists == 1 && $destination_exists == 0 ]]; then
        observed=$(eac3_sha256 "$EAC3_PERSISTENCE_SOURCE") || return 1
        [[ $observed == "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" ]] || return 1
        mv "$EAC3_PERSISTENCE_SOURCE" "$EAC3_PERSISTENCE_QUARANTINE" || return 1
        [[ ${EAC3_TEST_MODE:-0} == 1 ]] || sync -f "$(dirname "$EAC3_PERSISTENCE_SOURCE")" || return 1
    elif [[ $source_exists == 0 && $destination_exists == 1 ]]; then
        [[ $(eac3_sha256 "$EAC3_PERSISTENCE_QUARANTINE") == "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" ]] || return 1
    else
        return 1
    fi
    eac3_persistence_write_record committed \
        "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" \
        "$EAC3_PERSISTENCE_RECORD_EXPECTED_OWNER_SHA256" \
        "$EAC3_PERSISTENCE_RECORD_OWNER_STATE" \
        "$EAC3_PERSISTENCE_RECORD_OWNER_STATE_SHA256" \
        "$EAC3_PERSISTENCE_RECORD_TIMESTAMP" || return 1
    return 10
}

eac3_persistence_pre_wireplumber() {
    local reconcile_status=0 observed diagnostics
    eac3_persistence_init_paths || return 1
    eac3_persistence_lock_nonblocking || return 2
    eac3_persistence_reconcile_quarantine || reconcile_status=$?
    case $reconcile_status in
        0) ;;
        10)
            eac3_persistence_note "integration remains quarantined at $EAC3_PERSISTENCE_QUARANTINE"
            return 0
            ;;
        *) return 1 ;;
    esac

    diagnostics=$(mktemp "${TMPDIR:-/tmp}/steamos-eac3-static-compat.XXXXXX") || return 1
    if eac3_check_static_compatibility >"$diagnostics" 2>&1; then
        rm -f "$diagnostics"
        return 0
    fi
    while IFS= read -r line; do
        [[ -n $line ]] && eac3_persistence_note "$line"
    done <"$diagnostics"
    rm -f "$diagnostics"

    eac3_persistence_owner_identity || return 1
    [[ -f $EAC3_PERSISTENCE_SOURCE && ! -L $EAC3_PERSISTENCE_SOURCE &&
       ! -e $EAC3_PERSISTENCE_QUARANTINE && ! -L $EAC3_PERSISTENCE_QUARANTINE ]] || return 1
    observed=$(eac3_sha256 "$EAC3_PERSISTENCE_SOURCE") || return 1
    [[ $observed == "$EAC3_PERSISTENCE_EXPECTED_SHA" ]] || return 1
    eac3_persistence_write_record prepared "$observed" \
        "$EAC3_PERSISTENCE_EXPECTED_SHA" "$EAC3_PERSISTENCE_OWNER_STATE" \
        "$EAC3_PERSISTENCE_OWNER_STATE_SHA" || return 1
    if [[ ${EAC3_TEST_MODE:-0} == 1 &&
          ${EAC3_PERSISTENCE_TEST_FAIL_STEP:-} == after-prepare ]]; then
        return 1
    fi
    mv "$EAC3_PERSISTENCE_SOURCE" "$EAC3_PERSISTENCE_QUARANTINE" || return 1
    [[ ${EAC3_TEST_MODE:-0} == 1 ]] || sync -f "$(dirname "$EAC3_PERSISTENCE_SOURCE")" || return 1
    if [[ ${EAC3_TEST_MODE:-0} == 1 &&
          ${EAC3_PERSISTENCE_TEST_FAIL_STEP:-} == after-rename ]]; then
        return 1
    fi
    eac3_persistence_validate_record "$EAC3_PERSISTENCE_RECORD" || return 1
    eac3_persistence_write_record committed "$observed" \
        "$EAC3_PERSISTENCE_EXPECTED_SHA" "$EAC3_PERSISTENCE_OWNER_STATE" \
        "$EAC3_PERSISTENCE_OWNER_STATE_SHA" \
        "$EAC3_PERSISTENCE_RECORD_TIMESTAMP" || return 1
    eac3_persistence_note "compatibility drift quarantined only $EAC3_PERSISTENCE_SOURCE"
}

eac3_persistence_post_wireplumber() {
    local attempts interval profile sink old_default set_default=0
    local ready_budget grace_budget fallback_budget
    eac3_persistence_init_paths || return 1
    eac3_persistence_lock_nonblocking || return 2
    [[ ! -e $EAC3_PERSISTENCE_RECORD && ! -L $EAC3_PERSISTENCE_RECORD ]] || return 0
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        command -v pactl >/dev/null 2>&1 || return 1
    fi
    attempts=${EAC3_PERSISTENCE_POLL_ATTEMPTS:-100}
    interval=${EAC3_PERSISTENCE_POLL_INTERVAL:-0.1}
    if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
        [[ $attempts == 100 && $interval == 0.1 ]] || return 1
    fi
    [[ $attempts =~ ^[1-9][0-9]*$ && $interval =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1

    ready_budget=$(((attempts + 4) / 5))
    fallback_budget=$ready_budget
    grace_budget=$((attempts - ready_budget - fallback_budget))
    ((grace_budget > 0)) || grace_budget=1

    profile=
    for ((index=0; index<ready_budget; index++)); do
        profile=$(eac371_runtime_active_profile 2>/dev/null || true)
        [[ -n $profile ]] && break
        sleep "$interval"
    done
    case $profile in
        "$EAC3_PROFILE_ID") sink=$EAC3_SINK_NAME ;;
        "$EAC371_PROFILE_ID") sink=$EAC371_SINK_NAME ;;
        *) return 0 ;;
    esac
    for ((index=0; index<grace_budget; index++)); do
        [[ $(eac371_runtime_active_profile 2>/dev/null || true) == "$profile" ]] || return 0
        eac371_runtime_sink_exists "$sink" && return 0
        sleep "$interval"
    done

    [[ $(eac371_runtime_active_profile 2>/dev/null || true) == "$profile" ]] || return 0
    old_default=$(eac371_runtime_default_sink 2>/dev/null || true)
    [[ -z $old_default || $old_default == "$EAC3_SINK_NAME" ||
       $old_default == "$EAC371_SINK_NAME" ]] && set_default=1
    eac371_runtime_set_profile "$EAC3_STOCK_STEREO_PROFILE_ID" || return 1
    for ((index=0; index<fallback_budget; index++)); do
        if [[ $(eac371_runtime_active_profile 2>/dev/null || true) == "$EAC3_STOCK_STEREO_PROFILE_ID" ]] &&
           eac371_runtime_sink_exists "$EAC3_STOCK_STEREO_SINK_NAME"; then
            if [[ $set_default == 1 ]]; then
                eac371_runtime_set_default "$EAC3_STOCK_STEREO_SINK_NAME" || return 1
            fi
            eac3_persistence_note 'missing custom sink recovered to exact stock HDMI stereo profile'
            return 0
        fi
        sleep "$interval"
    done
    return 1
}

eac3_persistence_restore_quarantine_locked() {
    eac3_persistence_validate_record "$EAC3_PERSISTENCE_RECORD" || return 1
    [[ $EAC3_PERSISTENCE_RECORD_STATUS == committed ]] || return 1
    eac3_check_static_compatibility || return 1
    [[ ! -e $EAC3_PERSISTENCE_SOURCE && ! -L $EAC3_PERSISTENCE_SOURCE &&
       -f $EAC3_PERSISTENCE_QUARANTINE && ! -L $EAC3_PERSISTENCE_QUARANTINE &&
       $(eac3_sha256 "$EAC3_PERSISTENCE_QUARANTINE") == "$EAC3_PERSISTENCE_RECORD_EXPECTED_OWNER_SHA256" &&
       -f $EAC3_PERSISTENCE_RECORD_OWNER_STATE &&
       ! -L $EAC3_PERSISTENCE_RECORD_OWNER_STATE &&
       $(eac3_sha256 "$EAC3_PERSISTENCE_RECORD_OWNER_STATE") == "$EAC3_PERSISTENCE_RECORD_OWNER_STATE_SHA256" ]] || return 1
    eac3_persistence_write_record restore-prepared \
        "$EAC3_PERSISTENCE_RECORD_OBSERVED_SHA256" \
        "$EAC3_PERSISTENCE_RECORD_EXPECTED_OWNER_SHA256" \
        "$EAC3_PERSISTENCE_RECORD_OWNER_STATE" \
        "$EAC3_PERSISTENCE_RECORD_OWNER_STATE_SHA256" \
        "$EAC3_PERSISTENCE_RECORD_TIMESTAMP" || return 1
    if [[ ${EAC3_TEST_MODE:-0} == 1 &&
          ${EAC3_PERSISTENCE_TEST_FAIL_STEP:-} == after-restore-prepare ]]; then
        return 1
    fi
    mv "$EAC3_PERSISTENCE_QUARANTINE" "$EAC3_PERSISTENCE_SOURCE" || return 1
    [[ ${EAC3_TEST_MODE:-0} == 1 ]] || sync -f "$(dirname "$EAC3_PERSISTENCE_SOURCE")" || return 1
    if [[ ${EAC3_TEST_MODE:-0} == 1 &&
          ${EAC3_PERSISTENCE_TEST_FAIL_STEP:-} == after-restore-move ]]; then
        return 1
    fi
    eac3_persistence_archive_restored_record || return 1
    eac3_persistence_note 'restored the checksummed integration fragment; no service was restarted'
}

eac3_persistence_restore_quarantine() {
    eac3_persistence_init_paths || return 1
    eac3_persistence_lock_nonblocking || return 1
    eac3_persistence_restore_quarantine_locked
}

eac3_persistence_is_quarantined() {
    eac3_persistence_init_paths || return 1
    [[ -e $EAC3_PERSISTENCE_RECORD || -L $EAC3_PERSISTENCE_RECORD ||
       -e $EAC3_PERSISTENCE_QUARANTINE || -L $EAC3_PERSISTENCE_QUARANTINE ]]
}
