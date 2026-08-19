#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd -P)
DEPLOY_DIR="$PROJECT_DIR/deploy"
RECOVER="$DEPLOY_DIR/recover-7.1.sh"
# shellcheck source=lib/fixture.sh
source "$TEST_DIR/lib/fixture.sh"

temp_base=${TMPDIR:-/tmp}
fixture=$(mktemp -d "${temp_base%/}/steamos-eac3-71-activation.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
create_target_fixture "$fixture" "$DEPLOY_DIR" >/dev/null
root="$fixture/root"
target_home="$fixture/home/deck"
manifest="$fixture/compatibility.env"
legacy_artifact="$fixture/libasound_module_pcm_eac3.so"
candidate_artifact="$fixture/libasound_module_pcm_steamos_eac3_71.so"
runtime="$fixture/runtime"
mock_bin="$fixture/bin"
mkdir -p "$runtime" "$mock_bin"
eld="$root/proc/asound/card0/eld#0.0"
printf '%s\n' \
    'speakers                [0x4f] FL/FR LFE FC RL/RR RLC/RRC' \
    >>"$eld"
cp "$eld" "$fixture/eld-71.good"
awk '$1 == "speakers" {
        print "speakers                [0xffff] FL/FR LFE FC RL/RR RC FLC/FRC RLC/RRC FLW/FRW FLH/FRH TC FCH"
        next
    }
    { print }
' "$fixture/eld-71.good" >"$fixture/eld-71.superset"
if ! bash -c '
    source "$1"
    eac371_eld_supports_target "$2"
' bash "$DEPLOY_DIR/lib/71-common.sh" "$fixture/eld-71.good"; then
    printf 'ELD gate rejected the exact required 0x4f allocation\n' >&2
    exit 1
fi
if ! bash -c '
    source "$1"
    eac371_eld_supports_target "$2"
' bash "$DEPLOY_DIR/lib/71-common.sh" "$fixture/eld-71.superset"; then
    printf 'ELD gate rejected a valid 0xffff allocation superset\n' >&2
    exit 1
fi
for invalid_mask in '[0x0f]' '[0xzz]' '[0x10000]'; do
    awk -v invalid_mask="$invalid_mask" \
        '$1 == "speakers" { $2 = invalid_mask } { print }' \
        "$fixture/eld-71.good" >"$fixture/eld-71.invalid"
    if bash -c '
        source "$1"
        eac371_eld_supports_target "$2"
    ' bash "$DEPLOY_DIR/lib/71-common.sh" \
        "$fixture/eld-71.invalid"; then
        printf 'ELD gate accepted invalid speaker mask: %s\n' \
            "$invalid_mask" >&2
        exit 1
    fi
done
printf 'fixture legacy plugin\n' >"$legacy_artifact"
printf 'fixture paired-substream plugin\n' >"$candidate_artifact"

# Any accidental real runtime command in test mode is a hard test failure.
for command_name in systemctl pactl aplay; do
    printf '%s\n' \
        '#!/usr/bin/env bash' \
        "printf '%s\\n' '$command_name invoked' >>\"\${EAC3_71_TEST_RUNTIME_DIR:?}/forbidden\"" \
        'exit 97' >"$mock_bin/$command_name"
    chmod +x "$mock_bin/$command_name"
done

run_env=(
    env
    PATH="$mock_bin:$PATH"
    EAC3_TEST_MODE=1
    EAC3_ROOT="$root"
    EAC3_HOME="$target_home"
    EAC3_71_HOME="$target_home"
    EAC3_UNAME_M=x86_64
    EAC3_PACKAGE_DB="$fixture/packages.txt"
    EAC3_COMPAT_MANIFEST="$manifest"
    EAC3_SKIP_ELF_CHECK=1
    EAC3_71_TEST_RUNTIME_DIR="$runtime"
)

"${run_env[@]}" "$DEPLOY_DIR/install.sh" \
    --artifact "$legacy_artifact" \
    --version 0.1.5-fixture
# Model the immutable output of the separately tested archive staging gate.
candidate_base="$target_home/.local/share/steamos-eac3-71"
candidate_release="$candidate_base/releases/0.2.0-fixture"
mkdir -p \
    "$candidate_release/lib/alsa-lib" \
    "$candidate_release/lib/private-ffmpeg" \
    "$candidate_release/deploy/templates"
cp "$candidate_artifact" \
    "$candidate_release/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so"
cp "$DEPLOY_DIR/templates/hdmi-eac3-71.conf" \
    "$DEPLOY_DIR/templates/asoundrc.7.1.block.in" \
    "$DEPLOY_DIR/templates/99-steamos-eac3-71.conf.in" \
    "$candidate_release/deploy/templates/"
printf 'fixture private FFmpeg runtime\n' \
    >"$candidate_release/lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62.1"
printf 'fixture decoy private runtime\n' \
    >"$candidate_release/lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62.decoy"
ln -s libavcodec-steamos-eac3-7_1.so.62.1 \
    "$candidate_release/lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62"
printf '%s\n' \
    'lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62 -> libavcodec-steamos-eac3-7_1.so.62.1' \
    >"$candidate_release/PRIVATE_FFMPEG_LINKS"
candidate_plugin_sha=$(fixture_sha256 \
    "$candidate_release/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so")
printf '%s\n' \
    'RELEASE_VERSION=0.2.0-fixture' \
    'CORRECTED_FFMPEG_TREE=d604f38ac50f82456829473174f11fce8414d457' \
    'FFMPEG_PARENT_COMMIT=8518599cd135ce3cbad903197e9573ed48fbd9fb' \
    'FFMPEG_PARENT_TREE=7625a1491cc175e3c230ba664b3fe3bfae1fec41' \
    'DEPENDENT_PR_HEAD=92cf6e8cf4a00ae9c63ab13a05f773c1a71611c7' \
    'DEPENDENT_PR_PATCH_SHA256=ec6f85bc87734ff20c60af537371fe8cbd89deadf62e2215d433f2b878e77852' \
    'DEPENDENT_PR_TREE=063c1cc21e685bad00f122b73cac39ca43871f0e' \
    'CORRECTION_PATCH_SHA256=79e74bc0a35d2efcc12971c0b9175bad2b60078367f3050f3ad0e524e93e83d1' \
    'CORRECTION_TREE=60b514fc33f88185e6dae66b0f7115bd103a196f' \
    'ISOLATION_PATCH_SHA256=caa96f4779be1adf4025b1eee1b85562ed6f02640b3f1bd8e960d124ef01294f' \
    'SOURCE_DATE_EPOCH=1778272411' \
    'CORRESPONDING_SOURCE_ARCHIVE=ffmpeg-steamos-eac3-7_1-source-d604f38ac50f82456829473174f11fce8414d457-r2.tar.gz' \
    'CORRESPONDING_SOURCE_SHA256=1111111111111111111111111111111111111111111111111111111111111111' \
    'BUILD_SUFFIX=-steamos-eac3-7_1' \
    'PLUGIN_RELATIVE_PATH=lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so' \
    "PLUGIN_SHA256=$candidate_plugin_sha" \
    'PROFILE_ID=output:hdmi-eac3-surround71' \
    'INDEPENDENT_BITRATE_KBPS=768' \
    'DEPENDENT_BITRATE_KBPS=512' \
    'DEPENDENT_CHANMAP=0x1A00' \
    >"$candidate_release/manifest.env"
(
    cd "$candidate_release"
    sha256sum \
        ./lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so \
        ./lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62.1 \
        ./lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62.decoy \
        ./deploy/templates/hdmi-eac3-71.conf \
        ./deploy/templates/asoundrc.7.1.block.in \
        ./deploy/templates/99-steamos-eac3-71.conf.in \
        ./PRIVATE_FFMPEG_LINKS \
        ./manifest.env \
        >SHA256SUMS
)
ln -s releases/0.2.0-fixture "$candidate_base/candidate"

legacy_state="$target_home/.local/state/steamos-eac3/install.env"
# shellcheck disable=SC1090
source "$manifest"
# shellcheck disable=SC1090
source "$legacy_state"
legacy_asound_sha=$(fixture_sha256 "$ASOUNDRC")
legacy_wp_sha=$(fixture_sha256 "$WIREPLUMBER_CONFIG")
legacy_profile_path=$PROFILE_PATH
legacy_runtime_profile_path=$(awk -F'"' \
    '/device.profile-set = / { print $2; exit }' "$WIREPLUMBER_CONFIG")

reset_runtime() {
    printf '%s\n' "$EAC3_PROFILE_ID" >"$runtime/active_profile"
    printf '%s\n' "$EAC3_SINK_NAME" >"$runtime/default_sink"
    printf '%s\n' "$legacy_runtime_profile_path" >"$runtime/profile_set"
    printf '%s\n' \
        'alsa_output.usb-headphones' \
        "$EAC3_SINK_NAME" \
        'alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71' \
        >"$runtime/sinks"
    printf '%s\n' \
        'Name: alsa_card.usb-decoy' \
        "output:hdmi-eac3-surround71: Digital Surround 7.1 (HDMI/eARC, Dolby Digital Plus) (sinks: 1, sources: 0, priority: 800, available: yes)" \
        'device.profile-set = "/tmp/decoy-profile-set.conf"' \
        'Name: alsa_card.pci-0000_03_00.1' \
        "output:hdmi-eac3-surround: Digital Surround 5.1 (HDMI/eARC, Dolby Digital Plus) (sinks: 1, sources: 0, priority: 800, available: yes)" \
        "output:hdmi-eac3-surround71: Digital Surround 7.1 (HDMI/eARC, Dolby Digital Plus) (sinks: 1, sources: 0, priority: 800, available: yes)" \
        "device.profile-set = \"$legacy_runtime_profile_path\"" \
        >"$runtime/cards"
    rm -f "$runtime/restart_count" "$runtime/partial_restart_failed" \
        "$runtime/forbidden" "$runtime/sink_details" "$runtime/mapped_files"
}

set_selected_runtime_details() {
    printf '%s\n' \
        'Name: alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71' \
        'Sample Specification: s16le 8ch 48000Hz' \
        'Channel Map: front-left,front-right,rear-left,rear-right,front-center,lfe,side-left,side-right' \
        >"$runtime/sink_details"
    printf '%s\n' \
        "$PLUGIN_PATH" \
        "$RELEASE_DIR/lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62" \
        "$RELEASE_DIR/lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so.60" \
        >"$runtime/mapped_files"
}
reset_runtime

# Production hosts must honor both the legacy transaction lock and the 7.1
# overlay lock. macOS lacks flock, so these assertions run in the Linux pass.
if command -v flock >/dev/null 2>&1; then
    exec 7>"$target_home/.local/state/steamos-eac3/install.lock"
    flock -n 7
    if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
        printf 'activation bypassed the held legacy transaction lock\n' >&2
        exit 1
    fi
    flock -u 7
    mkdir -p "$target_home/.local/state/steamos-eac3-71"
    exec 6>"$target_home/.local/state/steamos-eac3-71/activation.lock"
    flock -n 6
    if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
        printf 'activation bypassed the held DD+ 7.1 transaction lock\n' >&2
        exit 1
    fi
    flock -u 6

    lock_sentinel="$fixture/lock-sentinel"
    printf 'must not be truncated\n' >"$lock_sentinel"
    legacy_lock="$target_home/.local/state/steamos-eac3/install.lock"
    mv "$legacy_lock" "$fixture/install.lock.real"
    ln -s "$lock_sentinel" "$legacy_lock"
    if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
        printf 'activation accepted a symlinked legacy lock\n' >&2
        exit 1
    fi
    [[ $(cat "$lock_sentinel") == 'must not be truncated' ]]
    rm -f "$legacy_lock"
    mv "$fixture/install.lock.real" "$legacy_lock"

    overlay_lock="$target_home/.local/state/steamos-eac3-71/activation.lock"
    mv "$overlay_lock" "$fixture/activation.lock.real"
    ln -s "$lock_sentinel" "$overlay_lock"
    if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
        printf 'activation accepted a symlinked DD+ 7.1 lock\n' >&2
        exit 1
    fi
    [[ $(cat "$lock_sentinel") == 'must not be truncated' ]]
    rm -f "$overlay_lock"
    mv "$fixture/activation.lock.real" "$overlay_lock"
fi

journal_path="$target_home/.local/state/steamos-eac3-71/transaction.env"
journal_sentinel="$fixture/journal-sentinel"
mkdir -p "$(dirname "$journal_path")"
printf 'must not be read as a journal\n' >"$journal_sentinel"
ln -s "$journal_sentinel" "$journal_path"
if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'activation accepted a symlinked transaction journal\n' >&2
    exit 1
fi
if "${run_env[@]}" "$RECOVER" >/dev/null 2>&1; then
    printf 'recovery accepted a symlinked transaction journal\n' >&2
    exit 1
fi
[[ $(cat "$journal_sentinel") == 'must not be read as a journal' ]]
rm -f "$journal_path"
printf 'not-a-valid-journal\n' >"$journal_path"
if "${run_env[@]}" "$RECOVER" >/dev/null 2>&1; then
    printf 'recovery accepted a malformed transaction journal\n' >&2
    exit 1
fi
rm -f "$journal_path"

# A failure after the first write restores both legacy files exactly and
# records the failed timestamped transaction without publishing active state.
rollback_sentinel="$fixture/predictable-temp-sentinel"
printf 'must not be overwritten\n' >"$rollback_sentinel"
ln -s "$rollback_sentinel" "$ASOUNDRC.rollback"
ln -s "$rollback_sentinel" "$WIREPLUMBER_CONFIG.rollback"
if "${run_env[@]}" EAC3_71_TEST_FAIL_STEP=after-asoundrc \
    "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'injected activation failure unexpectedly succeeded\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
[[ ! -e $target_home/.local/state/steamos-eac3-71/active.env ]]
compgen -G "$target_home/.local/state/steamos-eac3-71/activations/*/failure.env" \
    >/dev/null
[[ $(cat "$rollback_sentinel") == 'must not be overwritten' ]]
[[ -L $ASOUNDRC.rollback && -L $WIREPLUMBER_CONFIG.rollback ]]
state_predictable_tmp="$target_home/.local/state/steamos-eac3-71/active.env.tmp"
ln -s "$rollback_sentinel" "$state_predictable_tmp"

# A simulated untrappable interruption leaves a durable mixed-file journal.
# New transactions fail closed until explicit recovery restores exact 5.1.
if "${run_env[@]}" EAC3_71_TEST_FAIL_STEP=crash-after-asoundrc \
    "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'simulated activation crash unexpectedly succeeded\n' >&2
    exit 1
fi
[[ -f $target_home/.local/state/steamos-eac3-71/transaction.env ]]
[[ $(fixture_sha256 "$ASOUNDRC") != "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'activation bypassed an unfinished transaction journal\n' >&2
    exit 1
fi
journal="$target_home/.local/state/steamos-eac3-71/transaction.env"
# shellcheck disable=SC1090
source "$journal"
cp "$WIREPLUMBER_ROLLBACK_SOURCE" "$fixture/wp-rollback-source.good"
printf '# corrupt rollback source\n' >>"$WIREPLUMBER_ROLLBACK_SOURCE"
asound_mixed_sha=$(fixture_sha256 "$ASOUNDRC")
wp_mixed_sha=$(fixture_sha256 "$WIREPLUMBER_CONFIG")
if "${run_env[@]}" "$RECOVER" >/dev/null 2>&1; then
    printf 'recovery accepted one invalid rollback source\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$asound_mixed_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$wp_mixed_sha" ]]
[[ -f $journal ]]
cp "$fixture/wp-rollback-source.good" "$WIREPLUMBER_ROLLBACK_SOURCE"
"${run_env[@]}" "$RECOVER"
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
[[ ! -e $target_home/.local/state/steamos-eac3-71/transaction.env ]]

# Later interruption boundaries recover both file images and any state that
# became visible before the journal was committed.
for crash_step in crash-after-wireplumber crash-after-state; do
    if "${run_env[@]}" EAC3_71_TEST_FAIL_STEP="$crash_step" \
        "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
        printf 'simulated activation crash unexpectedly succeeded: %s\n' \
            "$crash_step" >&2
        exit 1
    fi
    [[ -f $journal_path ]]
    "${run_env[@]}" "$RECOVER"
    [[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
    [[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
    [[ ! -e $target_home/.local/state/steamos-eac3-71/active.env ]]
done

# Default activation changes only files. The running graph remains on the
# exact legacy 5.1 profile/default and no runtime command is invoked.
"${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh"
state="$target_home/.local/state/steamos-eac3-71/active.env"
[[ -f $state ]]
[[ $(grep -Fc '# BEGIN steamos-eac3 managed block v1' "$ASOUNDRC") -eq 1 ]]
[[ $(grep -Fc '# BEGIN steamos-eac3-7.1 managed block v1' "$ASOUNDRC") -eq 1 ]]
grep -Fq 'alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71' \
    "$WIREPLUMBER_CONFIG"
# shellcheck disable=SC1090
source "$state"
grep -Fxq ".include $legacy_profile_path" "$PROFILE_PATH"
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]
[[ ! -e $runtime/restart_count && ! -e $runtime/forbidden ]]
[[ $(cat "$rollback_sentinel") == 'must not be overwritten' ]]
[[ -L $state_predictable_tmp ]]
rm -f "$ASOUNDRC.rollback" "$WIREPLUMBER_CONFIG.rollback" "$state_predictable_tmp"
"${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed

# The old rollback's exact WirePlumber checksum must naturally interlock while
# the overlay is active; it must not remove either ALSA block.
if "${run_env[@]}" "$DEPLOY_DIR/rollback.sh" >/dev/null 2>&1; then
    printf 'legacy rollback bypassed active DD+ 7.1 integration\n' >&2
    exit 1
fi
[[ $(grep -Fc '# BEGIN steamos-eac3 managed block v1' "$ASOUNDRC") -eq 1 ]]
[[ $(grep -Fc '# BEGIN steamos-eac3-7.1 managed block v1' "$ASOUNDRC") -eq 1 ]]

# A simulated deactivation crash is recoverable without a runtime reload while
# 5.1 remains selected; then normal no-reload deactivation restores legacy.
if "${run_env[@]}" EAC3_71_TEST_FAIL_STEP=deactivate-crash-after-asoundrc \
    "$DEPLOY_DIR/deactivate-7.1.sh" >/dev/null 2>&1; then
    printf 'simulated deactivation crash unexpectedly succeeded\n' >&2
    exit 1
fi
[[ -f $target_home/.local/state/steamos-eac3-71/transaction.env ]]
"${run_env[@]}" "$RECOVER"
[[ -f $state ]]
[[ $(fixture_sha256 "$ASOUNDRC") == "$ASOUNDRC_ACTIVE_SHA256" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$WIREPLUMBER_ACTIVE_SHA256" ]]
"${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed

# A no-reload deactivation is safe while 5.1 remains selected and restores
# the exact byte images captured from the legacy installation.
"${run_env[@]}" "$DEPLOY_DIR/deactivate-7.1.sh"
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
[[ ! -e $state ]]
"${run_env[@]}" "$DEPLOY_DIR/verify.sh" --installed

# A requested activation reload fails before any write when the live speaker
# allocation cannot carry the required side and rear pairs.
awk '$1 == "speakers" { $2 = "[0x0f]" } { print }' \
    "$fixture/eld-71.good" >"$eld"
if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" \
    --reload-audio-stack >/dev/null 2>&1; then
    printf 'reload activation accepted an incomplete speaker allocation\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
cp "$fixture/eld-71.good" "$eld"

# A permanently failed requested stack restart restores the files but retains
# a durable journal because the running graph could not be proven recovered.
reset_runtime
if "${run_env[@]}" EAC3_71_TEST_FAIL_RESTART=1 \
    "$DEPLOY_DIR/activate-7.1.sh" --reload-audio-stack >/dev/null 2>&1; then
    printf 'activation succeeded after its requested stack restart failed\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
[[ ! -e $state ]]
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]
[[ -f $target_home/.local/state/steamos-eac3-71/transaction.env ]]
"${run_env[@]}" "$RECOVER" --reload-audio-stack
[[ ! -e $target_home/.local/state/steamos-eac3-71/transaction.env ]]
[[ $(cat "$runtime/profile_set") == "$legacy_runtime_profile_path" ]]
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]

# A realistic partial first restart mutates the graph, fails once, and is then
# fully recovered by the EXIT transaction handler.
reset_runtime
if "${run_env[@]}" EAC3_71_TEST_FAIL_RESTART=partial-once \
    "$DEPLOY_DIR/activate-7.1.sh" --reload-audio-stack >/dev/null 2>&1; then
    printf 'activation succeeded after a partial first stack restart\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
[[ $(cat "$runtime/restart_count") == 2 ]]
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]
[[ $(cat "$runtime/profile_set") == "$legacy_runtime_profile_path" ]]
[[ ! -e $target_home/.local/state/steamos-eac3-71/transaction.env ]]

# Even if profile/default requests succeed, a recovery restart that reports the
# wrong profile-set path is not exact restoration. Preserve the journal until a
# later recovery proves the legacy profile set as well.
reset_runtime
if "${run_env[@]}" \
    EAC3_71_TEST_FAIL_RESTART=partial-once \
    EAC3_71_TEST_RUNTIME_PROFILE_SET_OVERRIDE=/tmp/wrong-profile-set.conf \
    "$DEPLOY_DIR/activate-7.1.sh" --reload-audio-stack >/dev/null 2>&1; then
    printf 'activation accepted an inexact rollback profile set\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
[[ -f $target_home/.local/state/steamos-eac3-71/transaction.env ]]
[[ $(cat "$runtime/profile_set") == /tmp/wrong-profile-set.conf ]]
"${run_env[@]}" "$RECOVER" --reload-audio-stack
[[ ! -e $target_home/.local/state/steamos-eac3-71/transaction.env ]]
[[ $(cat "$runtime/profile_set") == "$legacy_runtime_profile_path" ]]
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]

# Reload activation uses only the mock runtime and restores the pre-reload
# legacy profile/default after loading the combined profile set.
reset_runtime
"${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" --reload-audio-stack
state="$target_home/.local/state/steamos-eac3-71/active.env"
# shellcheck disable=SC1090
source "$state"
[[ $(cat "$runtime/restart_count") == 1 ]]
[[ $(cat "$runtime/profile_set") == "$PROFILE_PATH" ]]
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]
[[ ! -e $runtime/forbidden ]]
"${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --runtime

# Active state is parsed as restricted data, not sourced as shell. Unsafe input,
# traversal paths, and symlinked rollback images all fail before runtime access.
cp "$state" "$fixture/active-state.good"
state_exec_marker="$fixture/active-state-was-executed"
printf 'MALICIOUS=$(touch %s)\n' "$state_exec_marker" >>"$state"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed >/dev/null 2>&1; then
    printf 'active-state parser accepted executable syntax\n' >&2
    exit 1
fi
[[ ! -e $state_exec_marker ]]
cp "$fixture/active-state.good" "$state"
sed "s|^RELEASE_DIR=.*|RELEASE_DIR=$candidate_base/releases/../0.2.0-fixture|" \
    "$fixture/active-state.good" >"$state"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed >/dev/null 2>&1; then
    printf 'active-state parser accepted a traversal release path\n' >&2
    exit 1
fi
cp "$fixture/active-state.good" "$state"
sed 's|^LEGACY_RUNTIME_PROFILE_PATH=.*|LEGACY_RUNTIME_PROFILE_PATH=/tmp/decoy-profile-set.conf|' \
    "$fixture/active-state.good" >"$state"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed >/dev/null 2>&1; then
    printf 'active-state parser accepted a substituted legacy runtime profile path\n' >&2
    exit 1
fi
cp "$fixture/active-state.good" "$state"
# shellcheck disable=SC1090
source "$state"
mv "$ASOUNDRC_BACKUP" "$ASOUNDRC_BACKUP.real"
ln -s "$(basename "$ASOUNDRC_BACKUP.real")" "$ASOUNDRC_BACKUP"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed >/dev/null 2>&1; then
    printf 'active verification accepted a symlinked rollback image\n' >&2
    exit 1
fi
rm -f "$ASOUNDRC_BACKUP"
mv "$ASOUNDRC_BACKUP.real" "$ASOUNDRC_BACKUP"
cp "$ALSA_BLOCK_PATH" "$fixture/asoundrc-71-block.good"
printf '# tampered rendered block\n' >>"$ALSA_BLOCK_PATH"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed >/dev/null 2>&1; then
    printf 'active verification accepted a modified rendered ALSA block\n' >&2
    exit 1
fi
cp "$fixture/asoundrc-71-block.good" "$ALSA_BLOCK_PATH"
private_codec_link="$RELEASE_DIR/lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62"
unlink "$private_codec_link"
ln -s libavcodec-steamos-eac3-7_1.so.62.decoy "$private_codec_link"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --installed >/dev/null 2>&1; then
    printf 'active verification accepted changed private-library link topology\n' >&2
    exit 1
fi
unlink "$private_codec_link"
ln -s libavcodec-steamos-eac3-7_1.so.62.1 "$private_codec_link"

# Runtime verification independently rejects every required DD+ 7.1 ELD
# dimension. Each mutation is restored before the next case.
for eld_case in monitor valid channels rate coding allocation rlrr rlcrrc; do
    awk -v eld_case="$eld_case" '
        eld_case == "monitor" && $1 == "monitor_present" { $2 = 0 }
        eld_case == "valid" && $1 == "eld_valid" { $2 = 0 }
        eld_case == "channels" && $1 == "sad1_channels" { $2 = 6 }
        eld_case == "rate" && $1 == "sad1_rates" { gsub(/48000/, "96000") }
        eld_case == "coding" && $1 == "sad1_coding_type" {
            sub(/E-AC-3\/DD\+/, "AC-3")
        }
        eld_case == "allocation" && $1 == "speakers" { $2 = "[0x0f]" }
        eld_case == "rlrr" && $1 == "speakers" {
            for (i = 1; i <= NF; i++) if ($i == "RL/RR") $i = ""
        }
        eld_case == "rlcrrc" && $1 == "speakers" {
            for (i = 1; i <= NF; i++) if ($i == "RLC/RRC") $i = ""
        }
        { print }
    ' "$fixture/eld-71.good" >"$eld"
    if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" \
        --runtime >/dev/null 2>&1; then
        printf 'runtime verification accepted malformed ELD case: %s\n' \
            "$eld_case" >&2
        exit 1
    fi
    cp "$fixture/eld-71.good" "$eld"
done

# Missing target sink forces selection to restore both prior values.
printf '%s\n' "$EAC3_SINK_NAME" >"$runtime/sinks"
if "${run_env[@]}" "$DEPLOY_DIR/select-7.1-profile.sh" >/dev/null 2>&1; then
    printf 'DD+ 7.1 selection succeeded without its sink\n' >&2
    exit 1
fi
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]

# An unavailable advertised profile is rejected before changing the current
# profile, even if a stale sink name remains listed.
cp "$runtime/cards" "$runtime/cards.bak"
awk '
    $1 == "Name:" { target = ($2 == "alsa_card.pci-0000_03_00.1") }
    target && /output:hdmi-eac3-surround71:/ {
        sub(/available: yes/, "available: no")
    }
    { print }
' "$runtime/cards.bak" >"$runtime/cards"
if "${run_env[@]}" "$DEPLOY_DIR/select-7.1-profile.sh" >/dev/null 2>&1; then
    printf 'DD+ 7.1 selection accepted an unavailable profile\n' >&2
    exit 1
fi
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]
mv "$runtime/cards.bak" "$runtime/cards"

# Successful selection reaches the exact 7.1 profile and default sink.
printf '%s\n' \
    'alsa_output.usb-headphones' \
    "$EAC3_SINK_NAME" \
    'alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71' \
    >"$runtime/sinks"
set_selected_runtime_details
sed -i.bak 's/8ch 48000Hz/6ch 48000Hz/' "$runtime/sink_details"
if "${run_env[@]}" "$DEPLOY_DIR/select-7.1-profile.sh" >/dev/null 2>&1; then
    printf 'DD+ 7.1 selection committed a malformed six-channel graph\n' >&2
    exit 1
fi
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == "$EAC3_SINK_NAME" ]]
rm -f "$runtime/sink_details.bak"
set_selected_runtime_details
"${run_env[@]}" "$DEPLOY_DIR/select-7.1-profile.sh"
[[ $(cat "$runtime/active_profile") == output:hdmi-eac3-surround71 ]]
[[ $(cat "$runtime/default_sink") == alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71 ]]
"${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --selected

# Selected verification rejects a wrong channel count and any private runtime
# mapping outside the exact activated release.
cp "$runtime/sink_details" "$runtime/sink_details.good"
sed 's/8ch 48000Hz/6ch 48000Hz/' "$runtime/sink_details.good" \
    >"$runtime/sink_details"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --selected >/dev/null 2>&1; then
    printf 'selected verification accepted a six-channel sink\n' >&2
    exit 1
fi
mv "$runtime/sink_details.good" "$runtime/sink_details"
cp "$runtime/mapped_files" "$runtime/mapped_files.good"
sed "s|$RELEASE_DIR/lib/private-ffmpeg/libavcodec|/tmp/libavcodec|" \
    "$runtime/mapped_files.good" >"$runtime/mapped_files"
if "${run_env[@]}" "$DEPLOY_DIR/verify-7.1.sh" --selected >/dev/null 2>&1; then
    printf 'selected verification accepted a private codec outside its release\n' >&2
    exit 1
fi
mv "$runtime/mapped_files.good" "$runtime/mapped_files"

# Active 7.1 cannot be deactivated without an explicit complete-stack reload.
active_asound_sha=$(fixture_sha256 "$ASOUNDRC")
active_wp_sha=$(fixture_sha256 "$WIREPLUMBER_CONFIG")
if "${run_env[@]}" "$DEPLOY_DIR/deactivate-7.1.sh" >/dev/null 2>&1; then
    printf 'active DD+ 7.1 deactivated without a reload\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$active_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$active_wp_sha" ]]

# Untrappable interruptions after both file restoration and after active-state
# movement are recovered back to the exact selected 7.1 transaction.
for crash_step in \
    deactivate-crash-after-wireplumber \
    deactivate-crash-after-state-move; do
    if "${run_env[@]}" EAC3_71_TEST_FAIL_STEP="$crash_step" \
        "$DEPLOY_DIR/deactivate-7.1.sh" --reload-audio-stack >/dev/null 2>&1; then
        printf 'simulated deactivation crash unexpectedly succeeded: %s\n' \
            "$crash_step" >&2
        exit 1
    fi
    [[ -f $journal_path ]]
    "${run_env[@]}" "$RECOVER" --reload-audio-stack
    [[ -f $state ]]
    [[ $(fixture_sha256 "$ASOUNDRC") == "$active_asound_sha" ]]
    [[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$active_wp_sha" ]]
    [[ $(cat "$runtime/active_profile") == output:hdmi-eac3-surround71 ]]
    [[ $(cat "$runtime/default_sink") == alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71 ]]
done

# A mid-deactivation failure restores the active file images and original
# 7.1 runtime choice, leaving the active transaction state intact.
if "${run_env[@]}" EAC3_71_TEST_FAIL_STEP=deactivate-after-asoundrc \
    "$DEPLOY_DIR/deactivate-7.1.sh" --reload-audio-stack >/dev/null 2>&1; then
    printf 'injected deactivation failure unexpectedly succeeded\n' >&2
    exit 1
fi
[[ -f $state ]]
[[ $(fixture_sha256 "$ASOUNDRC") == "$active_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$active_wp_sha" ]]
[[ $(cat "$runtime/active_profile") == output:hdmi-eac3-surround71 ]]
[[ $(cat "$runtime/default_sink") == alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71 ]]

printf 'alsa_output.usb-headphones\n' >"$runtime/default_sink"
# Recovery/deactivation must remain available even when a SteamOS update or
# disconnected display makes the forward compatibility gates fail.
cp "$root/etc/os-release" "$fixture/os-release.good"
sed 's/BUILD_ID=.*/BUILD_ID=unexpected-update/' "$fixture/os-release.good" \
    >"$root/etc/os-release"
cp "$eld" "$fixture/eld-before-deactivate"
awk '$1 == "monitor_present" { $2 = 0 } { print }' \
    "$fixture/eld-before-deactivate" >"$eld"
"${run_env[@]}" "$DEPLOY_DIR/deactivate-7.1.sh" --reload-audio-stack
cp "$fixture/os-release.good" "$root/etc/os-release"
cp "$fixture/eld-before-deactivate" "$eld"
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
[[ $(cat "$runtime/profile_set") == "$legacy_runtime_profile_path" ]]
[[ $(cat "$runtime/active_profile") == "$EAC3_PROFILE_ID" ]]
[[ $(cat "$runtime/default_sink") == alsa_output.usb-headphones ]]
[[ ! -e $state && ! -e $runtime/forbidden ]]
compgen -G "$target_home/.local/state/steamos-eac3-71/deactivated-*.env" >/dev/null
"${run_env[@]}" "$DEPLOY_DIR/verify.sh" --installed

# Legacy install state is also treated strictly as data. An executable-looking
# unknown key is rejected without running it or touching either managed file.
cp "$legacy_state" "$fixture/legacy-state.good"
legacy_exec_marker="$fixture/legacy-state-was-executed"
printf 'MALICIOUS=$(touch %s)\n' "$legacy_exec_marker" >>"$legacy_state"
if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'legacy-state parser accepted executable syntax\n' >&2
    exit 1
fi
[[ ! -e $legacy_exec_marker ]]
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
cp "$fixture/legacy-state.good" "$legacy_state"
mv "$legacy_state" "$fixture/legacy-state.regular"
ln -s "$fixture/legacy-state.regular" "$legacy_state"
if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'activation accepted a symlinked legacy install state\n' >&2
    exit 1
fi
rm -f "$legacy_state"
mv "$fixture/legacy-state.regular" "$legacy_state"

# A modified checksummed candidate is rejected before either managed file is
# touched.
candidate_plugin="$target_home/.local/share/steamos-eac3-71/releases/0.2.0-fixture/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so"
cp "$candidate_plugin" "$fixture/candidate-plugin.good"
printf 'tampered\n' >>"$candidate_plugin"
if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'activation accepted a modified candidate artifact\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
cp "$fixture/candidate-plugin.good" "$candidate_plugin"

# A newly introduced unlisted release file is rejected even when all listed
# checksums still match. This covers private dependency files loaded by SONAME.
candidate_unlisted="$target_home/.local/share/steamos-eac3-71/releases/0.2.0-fixture/lib/private-ffmpeg/unlisted.so"
printf 'unlisted private dependency\n' >"$candidate_unlisted"
if "${run_env[@]}" "$DEPLOY_DIR/activate-7.1.sh" >/dev/null 2>&1; then
    printf 'activation accepted an unchecksummed candidate release file\n' >&2
    exit 1
fi
[[ $(fixture_sha256 "$ASOUNDRC") == "$legacy_asound_sha" ]]
[[ $(fixture_sha256 "$WIREPLUMBER_CONFIG") == "$legacy_wp_sha" ]]
rm -f "$candidate_unlisted"

printf 'DD+ 7.1 activation transaction safety: ok\n'
