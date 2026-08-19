#!/usr/bin/env bash

set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=compatibility.env
source "${EAC3_COMPAT_MANIFEST:-$SCRIPT_DIR/compatibility.env}"
# shellcheck source=lib/compat.sh
source "$SCRIPT_DIR/lib/compat.sh"
# shellcheck source=lib/71-common.sh
source "$SCRIPT_DIR/lib/71-common.sh"
# shellcheck source=lib/persistence.sh
source "$SCRIPT_DIR/lib/persistence.sh"

mode=${1:-}
[[ $# -eq 1 ]] || {
    printf 'usage: %s --pre-wireplumber|--post-wireplumber|--restore-quarantine|--remove\n' "$0" >&2
    exit 2
}

case $mode in
    --pre-wireplumber)
        if ! eac3_persistence_pre_wireplumber; then
            eac3_persistence_note 'preflight failed open; stock WirePlumber startup remains unblocked'
        fi
        exit 0
        ;;
    --post-wireplumber)
        if ! eac3_persistence_post_wireplumber; then
            eac3_persistence_note 'poststart recovery failed open; WirePlumber remains running'
        fi
        exit 0
        ;;
    --restore-quarantine)
        eac3_persistence_restore_quarantine
        ;;
    --remove)
        eac3_persistence_note 'use rollback-persistence-guard.sh for checksummed removal'
        ;;
    *)
        printf 'unknown persistence guard mode: %s\n' "$mode" >&2
        exit 2
        ;;
esac
