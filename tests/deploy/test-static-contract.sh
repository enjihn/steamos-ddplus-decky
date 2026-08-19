#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd)
DEPLOY_DIR="$PROJECT_DIR/deploy"
PROFILE="$DEPLOY_DIR/templates/hdmi-eac3.conf"
ALSA="$DEPLOY_DIR/templates/asoundrc.block.in"
WIREPLUMBER="$DEPLOY_DIR/templates/99-steamos-eac3.conf.in"
PLUGIN="$PROJECT_DIR/plugin/pcm_eac3.c"
INSTALL="$DEPLOY_DIR/install.sh"
ROLLBACK="$DEPLOY_DIR/rollback.sh"
SELECT="$DEPLOY_DIR/select-profile.sh"
VERIFY="$DEPLOY_DIR/verify.sh"
REFRESH_UI="$DEPLOY_DIR/refresh-steam-audio-ui.sh"
COMMON="$DEPLOY_DIR/lib/common.sh"
LABEL='Digital Surround 5.1 (HDMI/eARC, Dolby Digital Plus)'

grep -Fxq '.include /usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf' "$PROFILE"
grep -Fq "description = $LABEL" "$PROFILE"
[[ $(grep -Fc "description = $LABEL" "$PROFILE") -eq 2 ]]
grep -Fq "[Profile output:hdmi-eac3-surround]" "$PROFILE"
grep -Fq 'skip-probe = yes' "$PROFILE"
grep -Fq "steamos_eac3:%f,3,'hw:%f,3',48000,768,6" "$PROFILE"
grep -Fq 'channel-map = front-left,front-right,rear-left,rear-right,front-center,lfe' "$PROFILE"
[[ $(grep -Fxc 'priority = 8' "$PROFILE") -eq 1 ]]
[[ $(grep -Fxc 'priority = 800' "$PROFILE") -eq 1 ]]
! grep -Fxq 'priority = 1' "$PROFILE"

grep -Fq 'pcm_type.steamos_eac3_impl' "$ALSA"
grep -Fq 'open "_snd_pcm_steamos_eac3_open"' "$ALSA"
grep -Fq 'pcm.steamos_eac3' "$ALSA"
grep -Fq 'device $DEVICE' "$ALSA"
grep -Fq 'default 768' "$ALSA"
! grep -Fq 'eld_file' "$ALSA"
grep -Fq 'SND_PCM_PLUGIN_DEFINE_FUNC(steamos_eac3)' "$PLUGIN"
grep -Fq 'SND_PCM_PLUGIN_SYMBOL(steamos_eac3)' "$PLUGIN"

grep -Fq 'device.name = "alsa_card.pci-0000_03_00.1"' "$WIREPLUMBER"
grep -Fq 'node.name = "alsa_output.pci-0000_03_00.1.hdmi-eac3-surround"' "$WIREPLUMBER"
grep -Fq 'api.alsa.start-delay = 1536' "$WIREPLUMBER"
grep -Fq 'api.alsa.headroom = 2048' "$WIREPLUMBER"
! grep -Fq 'device.name = "~' "$WIREPLUMBER"

if grep -R -E \
    'SPA_PLUGIN_DIR|ALSA_CONFIG_PATH|LD_LIBRARY_PATH|/usr/local/share/alsa-card-profile' \
    "$DEPLOY_DIR/templates"; then
    printf 'forbidden global path substitution in templates\n' >&2
    exit 1
fi

bash -n "$DEPLOY_DIR"/*.sh "$DEPLOY_DIR"/lib/*.sh
grep -Fq 'mv -Tf "$link_temp" "$current_link"' "$INSTALL"
grep -Fq -- '--reload-audio-stack' "$INSTALL"
grep -Fq -- '--reload-audio-stack' "$ROLLBACK"
grep -Fq 'pipewire.service' "$COMMON"
grep -Fq 'wireplumber.service' "$COMMON"
grep -Fq 'pipewire-pulse.service' "$COMMON"
grep -Fq 'eac3_sink_exists "$EAC3_SINK_NAME"' "$SELECT"
grep -Fq '"$SCRIPT_DIR/verify.sh" --selected' "$SELECT"
grep -Fq 'mode == --selected' "$VERIFY"
grep -Fq "grep -Fxq -- '-uimode=4'" "$REFRESH_UI"
grep -Fq 'kill -TERM "$old_pid"' "$REFRESH_UI"
! grep -Eq 'kill(all)?[[:space:]].*(steam|gamescope)|systemctl|pkill' "$REFRESH_UI"
if grep -R -n -E --include='*.md' \
    -- '--reload-wireplumber|restart only WirePlumber|restarts only WirePlumber' \
    "$PROJECT_DIR"; then
    printf 'unsafe WirePlumber-only activation instruction remains\n' >&2
    exit 1
fi
printf 'static deployment contract: ok\n'
