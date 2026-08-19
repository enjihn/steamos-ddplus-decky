#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd)
COMMON="$PROJECT_DIR/deploy/lib/common.sh"

fixture=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-audio-restart.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
mock_bin="$fixture/bin"
state_dir="$fixture/state"
mkdir -p "$mock_bin" "$state_dir"

cat >"$mock_bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -eu
state_dir=${EAC3_TEST_STATE:?}

if [[ $* == '--user restart pipewire.service wireplumber.service pipewire-pulse.service' ]]; then
    printf '%s\n' "$*" >"$state_dir/restart-args"
    : >"$state_dir/restarted"
    exit 0
fi
if [[ $* == '--user is-active --quiet pipewire.service wireplumber.service pipewire-pulse.service' ]]; then
    [[ -e $state_dir/restarted ]]
    exit
fi
if [[ ${1:-} == --user && ${2:-} == show && ${4:-} == -p &&
      ${5:-} == MainPID && ${6:-} == --value ]]; then
    unit=$3
    generation=1
    [[ ! -e $state_dir/restarted ]] || generation=2
    case $unit in
        pipewire.service) suffix=1 ;;
        wireplumber.service) suffix=2 ;;
        pipewire-pulse.service) suffix=3 ;;
        *) exit 2 ;;
    esac
    printf '%s00%s\n' "$generation" "$suffix"
    exit 0
fi
exit 2
EOF

cat >"$mock_bin/pactl" <<'EOF'
#!/usr/bin/env bash
set -eu
case $* in
    info)
        printf '%s\n' 'Default Sink: fixture'
        ;;
    'list cards')
        if [[ ${EAC3_TEST_NO_CARD:-0} != 1 ]]; then
            printf '%s\n' 'Name: alsa_card.pci-0000_03_00.1'
        fi
        ;;
    *)
        exit 2
        ;;
esac
EOF

cat >"$mock_bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$mock_bin/systemctl" "$mock_bin/pactl" "$mock_bin/sleep"

# shellcheck source=../../deploy/lib/common.sh
source "$COMMON"
TARGET_WIREPLUMBER_DEVICE_NAME=alsa_card.pci-0000_03_00.1
export EAC3_TEST_STATE="$state_dir"
PATH="$mock_bin:$PATH"
export PATH

eac3_restart_audio_stack >/dev/null
grep -Fxq -- \
    '--user restart pipewire.service wireplumber.service pipewire-pulse.service' \
    "$state_dir/restart-args"

rm -f "$state_dir/restarted" "$state_dir/restart-args"
if (EAC3_TEST_NO_CARD=1 eac3_restart_audio_stack >/dev/null 2>&1); then
    printf 'audio restart accepted a graph without the target HDMI card\n' >&2
    exit 1
fi

printf 'audio-stack restart safety: ok\n'
