#!/usr/bin/env bash

# Controlled, fail-closed profile selector for the live acceptance test. The
# profile also remains selectable in SteamOS; the plugin repeats the ELD gate
# on every open so a later display change cannot emit an unsupported stream.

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

eac3_assert_test_overrides_safe
eac3_require_not_quarantined "${EAC3_HOME:-$HOME}"
[[ ${EAC3_TEST_MODE:-0} != 1 ]] || eac3_die 'live selection is disabled in test mode'
eac3_check_compatibility yes ||
    eac3_die 'live ELD/ABI gate failed; profile was not changed'
"$SCRIPT_DIR/verify.sh" --runtime

previous_profile=$(pactl list cards | awk -v card="$TARGET_WIREPLUMBER_DEVICE_NAME" '
    $1 == "Name:" { in_card = ($2 == card) }
    in_card && $1 == "Active" && $2 == "Profile:" { print $3; exit }
')
[[ -n $previous_profile ]] || eac3_die 'could not determine the current HDMI card profile'
previous_default_sink=$(eac3_default_sink)
previous_card_sink=$(pactl list sinks short | awk '
    index($2, "alsa_output.pci-0000_03_00.1.") == 1 {
        print $2
        exit
    }
')

restore_previous=1
restore_previous_profile() {
    local restored=0

    pactl set-card-profile \
        "$TARGET_WIREPLUMBER_DEVICE_NAME" "$previous_profile" \
        >/dev/null 2>&1 || return 1
    for _ in {1..50}; do
        if [[ $(eac3_active_profile) == "$previous_profile" ]]; then
            if [[ -z $previous_card_sink ]] ||
               eac3_sink_exists "$previous_card_sink"; then
                restored=1
                break
            fi
        fi
        sleep 0.1
    done
    [[ $restored -eq 1 ]] || return 1

    if [[ -n $previous_default_sink ]] &&
       eac3_sink_exists "$previous_default_sink"; then
        pactl set-default-sink "$previous_default_sink" >/dev/null 2>&1 ||
            return 1
    fi
    return 0
}
restore_on_exit() {
    if [[ $restore_previous -eq 1 ]]; then
        restore_previous_profile ||
            eac3_note 'WARNING: automatic restoration of the previous audio profile failed'
    fi
}
trap restore_on_exit EXIT

pactl set-card-profile "$TARGET_WIREPLUMBER_DEVICE_NAME" "$EAC3_PROFILE_ID"
activated=0
for _ in {1..100}; do
    if [[ $(eac3_active_profile) == "$EAC3_PROFILE_ID" ]] &&
       eac3_sink_exists "$EAC3_SINK_NAME"; then
        activated=1
        break
    fi
    sleep 0.1
done
if [[ $activated -ne 1 ]]; then
    if restore_previous_profile; then
        restore_previous=0
        eac3_die 'DD+ profile did not create its sink; previous profile was restored'
    fi
    eac3_die 'DD+ profile did not create its sink and automatic restoration failed'
fi

pactl set-default-sink "$EAC3_SINK_NAME"
"$SCRIPT_DIR/verify.sh" --selected
restore_previous=0
eac3_note "selected $EAC3_PROFILE_LABEL; no test audio was played"
