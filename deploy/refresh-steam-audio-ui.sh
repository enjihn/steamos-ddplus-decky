#!/usr/bin/env bash

# Narrowly refresh the Steam GamepadUI webhelper after an intentional audio
# stack reload. This is never installed as a boot service and never touches
# Steam's main process, Gamescope, PipeWire, or WirePlumber.

set -o errexit
set -o nounset
set -o pipefail

mode=${1:---check}
[[ $# -eq 1 && ($mode == --check || $mode == --refresh) ]] || {
    printf 'usage: %s --check|--refresh\n' "$0" >&2
    exit 2
}
[[ $(uname -s) == Linux ]] || {
    printf 'Steam GamepadUI refresh is Linux-only\n' >&2
    exit 1
}

proc_root=${EAC3_PROC_ROOT:-/proc}
if [[ $proc_root != /proc ]]; then
    [[ ${EAC3_TEST_MODE:-0} == 1 && $proc_root == /* && $proc_root != / ]] || {
        printf 'alternate proc root is restricted to test mode\n' >&2
        exit 1
    }
fi

find_gamepadui_helpers() {
    local process pid cmdline executable uid
    for process in "$proc_root"/[0-9]*; do
        [[ -d $process && -r $process/cmdline && -r $process/status ]] || continue
        pid=${process##*/}
        cmdline=$(tr '\0' '\n' <"$process/cmdline") || continue
        grep -Fxq -- '-uimode=4' <<<"$cmdline" || continue
        executable=$(readlink "$process/exe" 2>/dev/null || true)
        [[ ${executable##*/} == steamwebhelper ]] || continue
        uid=$(awk '$1 == "Uid:" { print $2; exit }' "$process/status")
        [[ $uid == "$(id -u)" ]] || continue
        printf '%s\n' "$pid"
    done
}

mapfile -t helpers < <(find_gamepadui_helpers)
[[ ${#helpers[@]} -eq 1 ]] || {
    printf 'expected exactly one same-user GamepadUI steamwebhelper; found %s\n' \
        "${#helpers[@]}" >&2
    exit 1
}
old_pid=${helpers[0]}
printf 'validated GamepadUI steamwebhelper PID %s\n' "$old_pid"
[[ $mode == --refresh ]] || exit 0

kill -TERM "$old_pid"
new_pid=
for _ in {1..150}; do
    mapfile -t helpers < <(find_gamepadui_helpers)
    if [[ ${#helpers[@]} -eq 1 && ${helpers[0]} != "$old_pid" ]]; then
        new_pid=${helpers[0]}
        break
    fi
    sleep 0.1
done
[[ -n $new_pid ]] || {
    printf 'GamepadUI helper did not return after the narrow refresh\n' >&2
    exit 1
}
printf 'GamepadUI helper returned as PID %s; Steam and Gamescope were not signaled\n' \
    "$new_pid"
