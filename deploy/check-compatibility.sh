#!/usr/bin/env bash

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

require_capability=yes
if [[ ${1:-} == --allow-disconnected ]]; then
    require_capability=no
elif [[ $# -ne 0 ]]; then
    eac3_die 'usage: check-compatibility.sh [--allow-disconnected]'
fi

eac3_check_compatibility "$require_capability"
eac3_note 'pinned SteamOS ABI, hardware, stock profiles, and HDMI capability are compatible'
