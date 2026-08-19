#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd)
DEPLOY_DIR="$PROJECT_DIR/deploy"
# shellcheck source=lib/fixture.sh
source "$TEST_DIR/lib/fixture.sh"

fixture=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-compat.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
create_target_fixture "$fixture" "$DEPLOY_DIR" >/dev/null
root="$fixture/root"
manifest="$fixture/compatibility.env"

env \
    EAC3_TEST_MODE=1 \
    EAC3_ROOT="$root" \
    EAC3_UNAME_M=x86_64 \
    EAC3_PACKAGE_DB="$fixture/packages.txt" \
    EAC3_COMPAT_MANIFEST="$manifest" \
    "$DEPLOY_DIR/check-compatibility.sh"

cp "$root/proc/asound/card0/eld#0.0" "$fixture/eld-good"
awk '
    /^sad1_coding_type/ { $0 = "sad1_coding_type       [0x2] AC-3" }
    { print }
' "$fixture/eld-good" >"$root/proc/asound/card0/eld#0.0"
if env \
    EAC3_TEST_MODE=1 \
    EAC3_ROOT="$root" \
    EAC3_UNAME_M=x86_64 \
    EAC3_PACKAGE_DB="$fixture/packages.txt" \
    EAC3_COMPAT_MANIFEST="$manifest" \
    "$DEPLOY_DIR/check-compatibility.sh" >/dev/null 2>&1; then
    printf 'missing E-AC-3 capability passed the gate\n' >&2
    exit 1
fi

# Disconnected verification may inspect an already installed release, but ABI
# and stock-file drift must still fail.
env \
    EAC3_TEST_MODE=1 \
    EAC3_ROOT="$root" \
    EAC3_UNAME_M=x86_64 \
    EAC3_PACKAGE_DB="$fixture/packages.txt" \
    EAC3_COMPAT_MANIFEST="$manifest" \
    "$DEPLOY_DIR/check-compatibility.sh" --allow-disconnected

printf 'drifted\n' >>"$root/usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf"
if env \
    EAC3_TEST_MODE=1 \
    EAC3_ROOT="$root" \
    EAC3_UNAME_M=x86_64 \
    EAC3_PACKAGE_DB="$fixture/packages.txt" \
    EAC3_COMPAT_MANIFEST="$manifest" \
    "$DEPLOY_DIR/check-compatibility.sh" --allow-disconnected >/dev/null 2>&1; then
    printf 'stock profile drift passed the gate\n' >&2
    exit 1
fi

printf 'compatibility gate: ok\n'
