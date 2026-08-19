#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd)
DEPLOY_DIR="$PROJECT_DIR/deploy"
# shellcheck source=../../../deploy/lib/common.sh
source "$DEPLOY_DIR/lib/common.sh"

fixture=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-managed.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
asoundrc="$fixture/asoundrc"
original="$fixture/original"
block="$fixture/block"
static_source="$fixture/static-source"
static_destination="$fixture/static-destination"

printf '%s\n' \
    '# user-owned ALSA configuration' \
    'pcm.user_sink { type null }' \
    '' >"$asoundrc"
cp "$asoundrc" "$original"
eac3_replace_token '@PLUGIN_PATH@' '/fixture/current/libasound_module_pcm_eac3.so' \
    "$DEPLOY_DIR/templates/asoundrc.block.in" "$block"

eac3_preflight_managed_block "$block" "$asoundrc"
eac3_install_managed_block "$block" "$asoundrc"
eac3_preflight_managed_block "$block" "$asoundrc"
eac3_install_managed_block "$block" "$asoundrc"
[[ $(eac3_count_marker "$EAC3_MANAGED_BEGIN" "$asoundrc") -eq 1 ]]
eac3_remove_managed_block "$block" "$asoundrc" 1
cmp "$original" "$asoundrc"

# If .asoundrc did not exist before install, rollback removes the newly empty
# file instead of leaving a project-created shell behind.
absent_asoundrc="$fixture/absent-asoundrc"
eac3_install_managed_block "$block" "$absent_asoundrc"
eac3_remove_managed_block "$block" "$absent_asoundrc" 0
[[ ! -e $absent_asoundrc ]]

# A modified managed block must stop rollback rather than deleting user data.
eac3_install_managed_block "$block" "$asoundrc"
awk '
    /default 768/ && !changed { sub(/768/, "640"); changed = 1 }
    { print }
' "$asoundrc" >"$fixture/changed"
mv "$fixture/changed" "$asoundrc"
if (eac3_remove_managed_block "$block" "$asoundrc" 1) >/dev/null 2>&1; then
    printf 'changed managed block was removed unexpectedly\n' >&2
    exit 1
fi
grep -Fq 'default 640' "$asoundrc"

# A project-owned static filename is idempotent but never overwritten.
printf 'expected\n' >"$static_source"
eac3_atomic_install "$static_source" "$static_destination" 0644
eac3_atomic_install "$static_source" "$static_destination" 0644
printf 'user changed\n' >"$static_destination"
if (eac3_preflight_regular_file "$static_source" "$static_destination") >/dev/null 2>&1; then
    printf 'changed static file passed ownership preflight\n' >&2
    exit 1
fi
grep -Fxq 'user changed' "$static_destination"

printf 'managed-file safety: ok\n'
