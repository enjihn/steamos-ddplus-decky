#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd)
DEPLOY_DIR="$PROJECT_DIR/deploy"
# shellcheck source=lib/fixture.sh
source "$TEST_DIR/lib/fixture.sh"

fixture=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-install.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
create_target_fixture "$fixture" "$DEPLOY_DIR" >/dev/null
root="$fixture/root"
target_home="$fixture/home/deck"
manifest="$fixture/compatibility.env"
artifact="$fixture/libasound_module_pcm_eac3.so"
original_asoundrc="$fixture/asoundrc.original"
version=0.1.0-test

printf 'fixture shared object\n' >"$artifact"
printf '%s\n' \
    '# existing user configuration' \
    'pcm.existing { type null }' >"$target_home/.asoundrc"
cp "$target_home/.asoundrc" "$original_asoundrc"

run_env=(
    env
    EAC3_TEST_MODE=1
    EAC3_ROOT="$root"
    EAC3_HOME="$target_home"
    EAC3_UNAME_M=x86_64
    EAC3_PACKAGE_DB="$fixture/packages.txt"
    EAC3_COMPAT_MANIFEST="$manifest"
    EAC3_SKIP_ELF_CHECK=1
)

"${run_env[@]}" "$DEPLOY_DIR/install.sh" \
    --artifact "$artifact" \
    --version "$version"

release="$target_home/.local/share/steamos-eac3/releases/$version"
current="$target_home/.local/share/steamos-eac3/current"
wp="$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf"
[[ -L $current && $(readlink "$current") == "$release" ]]
[[ -f $release/lib/alsa-lib/libasound_module_pcm_eac3.so ]]
[[ -f $release/share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf ]]
grep -Fq "$current/lib/alsa-lib/libasound_module_pcm_eac3.so" "$target_home/.asoundrc"
grep -Fq "$current/share/alsa-card-profile/mixer/profile-sets/hdmi-eac3.conf" "$wp"

"${run_env[@]}" "$DEPLOY_DIR/verify.sh" --installed

# Exact reinstall is idempotent and does not duplicate the additive block.
"${run_env[@]}" "$DEPLOY_DIR/install.sh" \
    --artifact "$artifact" \
    --version "$version"
[[ $(grep -Fc '# BEGIN steamos-eac3 managed block v1' "$target_home/.asoundrc") -eq 1 ]]

# Upgrading must replace the current symlink itself. GNU mv otherwise follows
# a destination symlink-to-directory and strands the new link inside the old
# release while install state points at the new one.
old_release=$release
second_version=0.1.1-test
second_artifact="$fixture/libasound_module_pcm_eac3-v2.so"
second_deploy="$fixture/deploy-v2"
printf 'fixture shared object v2\n' >"$second_artifact"
cp -R "$DEPLOY_DIR" "$second_deploy"
printf '# fixture project-owned upgrade\n' \
    >>"$second_deploy/templates/99-steamos-eac3.conf.in"
"${run_env[@]}" "$second_deploy/install.sh" \
    --artifact "$second_artifact" \
    --version "$second_version"
release="$target_home/.local/share/steamos-eac3/releases/$second_version"
[[ -L $current && $(readlink "$current") == "$release" ]]
[[ -d $old_release && -d $release ]]
grep -Fq '# fixture project-owned upgrade' "$wp"
! find "$old_release" -maxdepth 1 -name '.current.*.tmp' -print -quit |
    grep -q .
"${run_env[@]}" "$second_deploy/verify.sh" --installed

# Rollback preflight must be all-or-nothing when a managed file was edited.
cp "$wp" "$fixture/wp-good"
printf '# user mutation\n' >>"$wp"
if "${run_env[@]}" "$DEPLOY_DIR/rollback.sh" >/dev/null 2>&1; then
    printf 'rollback accepted a modified managed file\n' >&2
    exit 1
fi
[[ -L $current ]]
grep -Fq '# BEGIN steamos-eac3 managed block v1' "$target_home/.asoundrc"
cp "$fixture/wp-good" "$wp"

"${run_env[@]}" "$second_deploy/rollback.sh"
[[ ! -e $wp ]]
[[ ! -e $current ]]
[[ -d $release ]]
cmp "$original_asoundrc" "$target_home/.asoundrc"
[[ ! -e $target_home/.local/state/steamos-eac3/install.env ]]
compgen -G "$target_home/.local/state/steamos-eac3/rollback-*.env" >/dev/null

# The pinned stock fixture files were never modified.
grep -Fxq 'fixture stock hdmi-ac3' \
    "$root/usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf"
grep -Fxq 'fixture Valve WirePlumber rule' \
    "$root/etc/wireplumber/wireplumber.conf.d/alsa-card0.conf"

"${run_env[@]}" "$second_deploy/rollback.sh"
printf 'install and rollback: ok\n'
