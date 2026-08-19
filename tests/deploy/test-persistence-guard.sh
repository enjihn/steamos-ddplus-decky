#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd -P)
DEPLOY_DIR=$PROJECT_DIR/deploy
GUARD=$DEPLOY_DIR/persistence-guard.sh
INSTALL_GUARD=$DEPLOY_DIR/install-persistence-guard.sh
ROLLBACK_GUARD=$DEPLOY_DIR/rollback-persistence-guard.sh
# shellcheck source=lib/fixture.sh
source "$TEST_DIR/lib/fixture.sh"
# shellcheck source=../../deploy/compatibility.env
source "$DEPLOY_DIR/compatibility.env"
profile_71=output:hdmi-eac3-surround71
sink_71=alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71

bash -n "$GUARD" "$INSTALL_GUARD" "$ROLLBACK_GUARD" \
    "$DEPLOY_DIR/lib/persistence.sh"
preflight=$DEPLOY_DIR/templates/steamos-eac3-preflight.service
poststart=$DEPLOY_DIR/templates/steamos-eac3-poststart.service
dropin=$DEPLOY_DIR/templates/90-steamos-eac3-persistence.conf
grep -Fxq 'Before=wireplumber.service' "$preflight"
grep -Fxq 'TimeoutStartSec=5s' "$preflight"
grep -Fxq 'After=wireplumber.service pipewire.service pipewire-pulse.service' "$poststart"
grep -Fxq 'TimeoutStartSec=15s' "$poststart"
grep -Fxq 'Wants=steamos-eac3-preflight.service steamos-eac3-poststart.service' "$dropin"
grep -Fxq 'After=steamos-eac3-preflight.service' "$dropin"
grep -Fxq 'Before=steamos-eac3-poststart.service' "$dropin"
! grep -Rq '^Requires=' "$preflight" "$poststart" "$dropin"
! grep -Rq '^ExecStartPre=' "$preflight" "$poststart" "$dropin"

fixture=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-persistence.XXXXXX")
trap 'find "$fixture" -depth -delete' EXIT
create_target_fixture "$fixture" "$DEPLOY_DIR" >/dev/null
root=$fixture/root
target_home=$fixture/home/deck
manifest=$fixture/compatibility.env
artifact=$fixture/libasound_module_pcm_eac3.so
systemctl_log=$fixture/systemctl.log
printf 'fixture legacy DD+ plugin\n' >"$artifact"
: >"$systemctl_log"
run_env=(
    env
    EAC3_TEST_MODE=1
    EAC3_ROOT="$root"
    EAC3_HOME="$target_home"
    EAC3_71_HOME="$target_home"
    EAC3_UNAME_M=x86_64
    EAC3_PACKAGE_DB="$fixture/packages.txt"
    EAC3_COMPAT_MANIFEST="$manifest"
    EAC3_SKIP_ELF_CHECK=1
    EAC3_SYSTEMCTL_LOG="$systemctl_log"
)
"${run_env[@]}" "$DEPLOY_DIR/install.sh" \
    --artifact "$artifact" --version 0.1.5-persistence-test
config=$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf
quarantine=$config.steamos-eac3-quarantined
record=$target_home/.local/state/steamos-eac3/persistence-quarantine.env
install_state=$target_home/.local/state/steamos-eac3/install.env
asound=$target_home/.asoundrc
release=$target_home/.local/share/steamos-eac3/releases/0.1.5-persistence-test
cp "$asound" "$fixture/asound.baseline"
cp "$config" "$fixture/config.baseline"
cp "$install_state" "$fixture/install.baseline"
(
    cd "$release"
    find . -type f -print0 | sort -z | xargs -0 sha256sum
) >"$fixture/release.baseline"

"${run_env[@]}" "$INSTALL_GUARD"
"${run_env[@]}" "$INSTALL_GUARD"
[[ $(grep -Fxc -- '--user daemon-reload' "$systemctl_log") -eq 2 ]]
installed_guard=$target_home/.local/libexec/steamos-eac3/persistence-guard
[[ -x $installed_guard ]]

# A passing preflight is a strict no-op.
before_config=$(fixture_sha256 "$config")
"${run_env[@]}" "$installed_guard" --pre-wireplumber
[[ $(fixture_sha256 "$config") == "$before_config" ]]
[[ ! -e $record && ! -e $quarantine ]]

# A prepared write-ahead record is safely reconciled on the next invocation.
sed -i 's/^BUILD_ID=.*/BUILD_ID=drifted/' "$root/etc/os-release"
"${run_env[@]}" EAC3_PERSISTENCE_TEST_FAIL_STEP=after-prepare \
    "$installed_guard" --pre-wireplumber
[[ -f $record && -f $config && ! -e $quarantine ]]
grep -Fxq 'STATUS=prepared' "$record"
"${run_env[@]}" "$installed_guard" --pre-wireplumber
[[ ! -e $config && -f $quarantine ]]
grep -Fxq 'STATUS=committed' "$record"

# Quarantine moves only the checksummed project-owned WirePlumber fragment.
cmp "$asound" "$fixture/asound.baseline"
cmp "$install_state" "$fixture/install.baseline"
(
    cd "$release"
    find . -type f -print0 | sort -z | xargs -0 sha256sum
) >"$fixture/release.after"
cmp "$fixture/release.baseline" "$fixture/release.after"
if "${run_env[@]}" "$DEPLOY_DIR/verify.sh" --installed >/dev/null 2>&1; then
    printf 'forward verification accepted a quarantined integration\n' >&2
    exit 1
fi
if "${run_env[@]}" "$installed_guard" --restore-quarantine >/dev/null 2>&1; then
    printf 'quarantine restoration ignored compatibility drift\n' >&2
    exit 1
fi

sed -i 's/^BUILD_ID=.*/BUILD_ID=20260721.1001/' "$root/etc/os-release"

# Rollback authenticates every installed helper before executing any restore
# logic. A modified executable must neither run nor move the quarantine.
cp "$installed_guard" "$fixture/installed-guard.baseline"
printf '\nprintf attempted-execution >%q\n' "$fixture/untrusted-guard-ran" >>"$installed_guard"
if "${run_env[@]}" "$ROLLBACK_GUARD" --restore-quarantine >/dev/null 2>&1; then
    printf 'rollback accepted a changed installed guard\n' >&2
    exit 1
fi
[[ ! -e $fixture/untrusted-guard-ran && ! -e $config && -f $quarantine ]]
cp "$fixture/installed-guard.baseline" "$installed_guard"
chmod 0755 "$installed_guard"

if "${run_env[@]}" EAC3_PERSISTENCE_TEST_FAIL_STEP=after-restore-prepare \
    "$installed_guard" --restore-quarantine >/dev/null 2>&1; then
    printf 'injected restore interruption unexpectedly succeeded\n' >&2
    exit 1
fi
grep -Fxq 'STATUS=restore-prepared' "$record"
[[ ! -e $config && -f $quarantine ]]

# A destination-only interrupted restore is never recertified as committed
# after compatibility drifts unless its content still matches the record.
cp "$quarantine" "$fixture/quarantine.before-tamper"
printf '# corrupt quarantine\n' >>"$quarantine"
sed -i 's/^BUILD_ID=.*/BUILD_ID=drifted/' "$root/etc/os-release"
"${run_env[@]}" "$installed_guard" --pre-wireplumber
grep -Fxq 'STATUS=restore-prepared' "$record"
[[ ! -e $config && -f $quarantine ]]
cp "$fixture/quarantine.before-tamper" "$quarantine"
sed -i 's/^BUILD_ID=.*/BUILD_ID=20260721.1001/' "$root/etc/os-release"

"${run_env[@]}" "$installed_guard" --pre-wireplumber
cmp "$config" "$fixture/config.baseline"
[[ ! -e $record && ! -e $quarantine ]]

# A crash after the rename also reconciles without losing either copy.
sed -i 's/^BUILD_ID=.*/BUILD_ID=drifted/' "$root/etc/os-release"
"${run_env[@]}" EAC3_PERSISTENCE_TEST_FAIL_STEP=after-rename \
    "$installed_guard" --pre-wireplumber
[[ ! -e $config && -f $quarantine && -f $record ]]
grep -Fxq 'STATUS=prepared' "$record"
"${run_env[@]}" "$installed_guard" --pre-wireplumber
grep -Fxq 'STATUS=committed' "$record"
sed -i 's/^BUILD_ID=.*/BUILD_ID=20260721.1001/' "$root/etc/os-release"
if "${run_env[@]}" EAC3_PERSISTENCE_TEST_FAIL_STEP=after-restore-move \
    "$installed_guard" --restore-quarantine >/dev/null 2>&1; then
    printf 'injected post-move restore interruption unexpectedly succeeded\n' >&2
    exit 1
fi
[[ -f $config && ! -e $quarantine ]]
grep -Fxq 'STATUS=restore-prepared' "$record"
"${run_env[@]}" "$installed_guard" --pre-wireplumber
[[ -f $config && ! -e $record && ! -e $quarantine ]]

# A changed/unowned project path is never moved merely because compatibility
# also drifted.
printf '# user modification\n' >>"$config"
sed -i 's/^BUILD_ID=.*/BUILD_ID=drifted/' "$root/etc/os-release"
"${run_env[@]}" "$installed_guard" --pre-wireplumber
[[ -f $config && ! -e $quarantine && ! -e $record ]]
cp "$fixture/config.baseline" "$config"
sed -i 's/^BUILD_ID=.*/BUILD_ID=20260721.1001/' "$root/etc/os-release"

# Lock contention skips the boot preflight and still exits success.
lock=$target_home/.local/state/steamos-eac3/persistence.lock
exec 8<>"$lock"
flock -n 8
"${run_env[@]}" "$installed_guard" --pre-wireplumber
flock -u 8

runtime=$fixture/runtime
mkdir -p "$runtime"
printf '%s\n' "$EAC3_STOCK_STEREO_SINK_NAME" >"$runtime/sinks"
printf '%s\n' "$EAC3_PROFILE_ID" >"$runtime/active_profile"
printf '%s\n' "$EAC3_SINK_NAME" >"$runtime/default_sink"
post_env=(
    "${run_env[@]}"
    EAC3_71_TEST_RUNTIME_DIR="$runtime"
    EAC3_PERSISTENCE_POLL_ATTEMPTS=1
    EAC3_PERSISTENCE_POLL_INTERVAL=0
)
"${post_env[@]}" "$installed_guard" --post-wireplumber
[[ $(<"$runtime/active_profile") == "$EAC3_STOCK_STEREO_PROFILE_ID" ]]
[[ $(<"$runtime/default_sink") == "$EAC3_STOCK_STEREO_SINK_NAME" ]]

# An intentional USB/Bluetooth default is preserved during HDMI fallback.
printf '%s\n' "$profile_71" >"$runtime/active_profile"
printf '%s\n' bluez_output.fixture >"$runtime/default_sink"
"${post_env[@]}" "$installed_guard" --post-wireplumber
[[ $(<"$runtime/active_profile") == "$EAC3_STOCK_STEREO_PROFILE_ID" ]]
[[ $(<"$runtime/default_sink") == bluez_output.fixture ]]

# Noncustom selections and healthy custom sinks are strict no-ops.
printf '%s\n' output:hdmi-surround71 >"$runtime/active_profile"
printf '%s\n' bluez_output.fixture >"$runtime/default_sink"
"${post_env[@]}" "$installed_guard" --post-wireplumber
[[ $(<"$runtime/active_profile") == output:hdmi-surround71 ]]
printf '%s\n' "$profile_71" >"$runtime/active_profile"
printf '%s\n' "$sink_71" >"$runtime/sinks"
"${post_env[@]}" "$installed_guard" --post-wireplumber
[[ $(<"$runtime/active_profile") == "$profile_71" ]]

# A deliberate profile change during the grace window is never overwritten.
printf '%s\n' "$profile_71" >"$runtime/active_profile"
: >"$runtime/sinks"
env "${run_env[@]:1}" \
    EAC3_71_TEST_RUNTIME_DIR="$runtime" \
    EAC3_PERSISTENCE_POLL_ATTEMPTS=10 \
    EAC3_PERSISTENCE_POLL_INTERVAL=0.05 \
    "$installed_guard" --post-wireplumber &
guard_pid=$!
sleep 0.12
printf '%s\n' output:hdmi-surround71 >"$runtime/active_profile"
wait "$guard_pid"
[[ $(<"$runtime/active_profile") == output:hdmi-surround71 ]]

"${run_env[@]}" "$ROLLBACK_GUARD"
[[ ! -e $installed_guard ]]
[[ -f $config && ! -e $quarantine ]]
cmp "$asound" "$fixture/asound.baseline"
[[ $(grep -Fxc -- '--user daemon-reload' "$systemctl_log") -eq 3 ]]

printf 'persistence guard deployment contract: ok\n'
