#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
PROJECT_DIR=$(cd -- "$TEST_DIR/../.." && pwd -P)
DEPLOY_DIR="$PROJECT_DIR/deploy"
PROFILE="$DEPLOY_DIR/templates/hdmi-eac3-71.conf"
ALSA="$DEPLOY_DIR/templates/asoundrc.7.1.block.in"
WIREPLUMBER="$DEPLOY_DIR/templates/99-steamos-eac3-71.conf.in"
STAGE="$DEPLOY_DIR/stage-7.1-release.sh"
UNSTAGE="$DEPLOY_DIR/unstage-7.1-release.sh"
# shellcheck source=lib/fixture.sh
source "$TEST_DIR/lib/fixture.sh"

profile_51="$DEPLOY_DIR/templates/hdmi-eac3.conf"
label_51='Digital Surround 5.1 (HDMI/eARC, Dolby Digital Plus)'
label_71='Digital Surround 7.1 (HDMI/eARC, Dolby Digital Plus)'

# The combined profile set includes the verified 5.1 profile set by absolute
# path at activation time, preserving that file byte-for-byte, and adds a
# separately named 8-channel peer in Valve ACP channel order.
grep -Fxq '.include @EAC3_51_PROFILE_SET_PATH@' "$PROFILE"
grep -Fq "[Profile output:hdmi-eac3-surround71]" "$PROFILE"
grep -Fq "description = $label_71" "$PROFILE"
grep -Fq "steamos_eac3_7_1:%f,3,'hw:%f,3',48000,768,512,8" "$PROFILE"
grep -Fq 'channel-map = front-left,front-right,rear-left,rear-right,front-center,lfe,side-left,side-right' "$PROFILE"
[[ $(grep -Fxc 'priority = 8' "$PROFILE") -eq 1 ]]
[[ $(grep -Fxc 'priority = 800' "$PROFILE") -eq 1 ]]
[[ $(grep -Fxc 'skip-probe = yes' "$PROFILE") -eq 1 ]]

# Guard the source 5.1 profile contract and ensure the candidate does not
# shadow any of its mapping/profile sections.
grep -Fq "description = $label_51" "$profile_51"
grep -Fq "[Profile output:hdmi-eac3-surround]" "$profile_51"
! grep -Fq "[Profile output:hdmi-eac3-surround]" "$PROFILE"
! grep -Fq "[Mapping hdmi-eac3-surround]" "$PROFILE"

grep -Fq 'pcm_type.steamos_eac3_7_1_impl' "$ALSA"
grep -Fq 'open "_snd_pcm_steamos_eac3_7_1_open"' "$ALSA"
grep -Fq 'pcm.steamos_eac3_7_1' "$ALSA"
grep -Fq 'default 48000' "$ALSA"
grep -Fq 'default 768' "$ALSA"
grep -Fq 'default 512' "$ALSA"
grep -Fq 'default 8' "$ALSA"
! grep -Fq 'pcm.steamos_eac3 {' "$ALSA"

grep -Fq 'device.name = "alsa_card.pci-0000_03_00.1"' "$WIREPLUMBER"
for sink in \
    alsa_output.pci-0000_03_00.1.hdmi-eac3-surround \
    alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71; do
    grep -Fq "node.name = \"$sink\"" "$WIREPLUMBER"
done
[[ $(grep -Fxc '        api.alsa.start-delay = 1536' "$WIREPLUMBER") -eq 2 ]]
[[ $(grep -Fxc '        api.alsa.headroom = 2048' "$WIREPLUMBER") -eq 2 ]]

if grep -R -E \
    'SPA_PLUGIN_DIR|ALSA_CONFIG_PATH|LD_LIBRARY_PATH|/usr/local/share/alsa-card-profile' \
    "$PROFILE" "$ALSA" "$WIREPLUMBER"; then
    printf 'forbidden global path substitution in 7.1 templates\n' >&2
    exit 1
fi

bash -n "$STAGE" "$UNSTAGE"
for forbidden in systemctl pactl wpctl aplay speaker-test; do
    if grep -Fq "$forbidden" "$STAGE" "$UNSTAGE"; then
        printf 'dormant staging script contains runtime command: %s\n' "$forbidden" >&2
        exit 1
    fi
done

for tool in cc file readelf sha256sum stat tar; do
    command -v "$tool" >/dev/null 2>&1 || {
        printf 'missing candidate-test tool: %s\n' "$tool" >&2
        exit 1
    }
done

temp_base=${TMPDIR:-/tmp}
fixture=$(mktemp -d "${temp_base%/}/steamos-eac3-71-stage.XXXXXX")
trap 'find "$fixture" -depth -delete' EXIT
create_target_fixture "$fixture" "$DEPLOY_DIR" >/dev/null
root="$fixture/root"
target_home="$fixture/home/deck"
manifest="$fixture/compatibility.env"
legacy_artifact="$fixture/libasound_module_pcm_eac3.so"
printf 'fixture legacy DD+ 5.1 plugin\n' >"$legacy_artifact"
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
)
"${run_env[@]}" "$DEPLOY_DIR/install.sh" \
    --artifact "$legacy_artifact" --version 0.1.5-stage-contract
cp "$target_home/.asoundrc" "$fixture/asoundrc.before"
cp "$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" \
    "$fixture/wireplumber.before"

package_parent="$fixture/package"
version=0.2.0-test
top="steamos-eac3-71-$version"
package_root="$package_parent/$top"
private_lib="$package_root/lib/private-ffmpeg"
mkdir -p \
    "$package_root/bin" \
    "$package_root/lib/alsa-lib" \
    "$private_lib" \
    "$package_root/licenses" \
    "$package_root/deploy/templates" \
    "$fixture/src"

cat >"$fixture/src/avutil.c" <<'EOF'
int steamos_private_avutil(void) { return 7; }
EOF
cat >"$fixture/src/avcodec.c" <<'EOF'
extern int steamos_private_avutil(void);
int steamos_private_avcodec(void) { return steamos_private_avutil(); }
EOF
cat >"$fixture/src/plugin.c" <<'EOF'
extern int steamos_private_avcodec(void);
extern int steamos_private_avutil(void);
int _snd_pcm_steamos_eac3_7_1_open(void) {
    return steamos_private_avcodec() + steamos_private_avutil();
}
EOF
cat >"$fixture/src/selftest.c" <<'EOF'
extern int steamos_private_avcodec(void);
extern int steamos_private_avutil(void);
int main(void) {
    return steamos_private_avcodec() == 7 && steamos_private_avutil() == 7 ? 0 : 1;
}
EOF
cat >"$fixture/src/avutil.map" <<'EOF'
LIBAVUTIL_STEAMOS_EAC3_7_1_60 {
    global: steamos_private_avutil;
    local: *;
};
EOF
cat >"$fixture/src/avcodec.map" <<'EOF'
LIBAVCODEC_STEAMOS_EAC3_7_1_62 {
    global: steamos_private_avcodec;
    local: *;
};
EOF

suffix=-steamos-eac3-7_1
cc -shared -fPIC "$fixture/src/avutil.c" \
    -Wl,--version-script,"$fixture/src/avutil.map" \
    -Wl,-soname,"libavutil${suffix}.so.60" \
    -Wl,--enable-new-dtags -Wl,-rpath,'$ORIGIN:$ORIGIN/../lib' \
    -o "$private_lib/libavutil${suffix}.so.60.30.100"
ln -s "libavutil${suffix}.so.60.30.100" \
    "$private_lib/libavutil${suffix}.so.60"

cc -shared -fPIC "$fixture/src/avcodec.c" \
    -Wl,--version-script,"$fixture/src/avcodec.map" \
    -L"$private_lib" -Wl,--no-as-needed \
    -Wl,-l:"libavutil${suffix}.so.60" \
    -Wl,-soname,"libavcodec${suffix}.so.62" \
    -Wl,--enable-new-dtags -Wl,-rpath,'$ORIGIN:$ORIGIN/../lib' \
    -o "$private_lib/libavcodec${suffix}.so.62.30.100"
ln -s "libavcodec${suffix}.so.62.30.100" \
    "$private_lib/libavcodec${suffix}.so.62"

plugin="$package_root/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so"
cc -shared -fPIC "$fixture/src/plugin.c" \
    -L"$private_lib" -Wl,--no-as-needed \
    -Wl,-l:"libavcodec${suffix}.so.62" \
    -Wl,-l:"libavutil${suffix}.so.60" \
    -Wl,--enable-new-dtags -Wl,-rpath,'$ORIGIN/../private-ffmpeg' \
    -o "$plugin"
cc "$fixture/src/selftest.c" \
    -L"$private_lib" -Wl,--no-as-needed \
    -Wl,-l:"libavcodec${suffix}.so.62" \
    -Wl,-l:"libavutil${suffix}.so.60" \
    -Wl,--enable-new-dtags \
    -Wl,-rpath,'$ORIGIN/../lib/private-ffmpeg' \
    -o "$package_root/bin/pcm-eac3-71-selftest"

cp "$PROFILE" "$ALSA" "$WIREPLUMBER" "$package_root/deploy/templates/"
for record in \
    BUILD_PROVENANCE.env \
    FFMPEG_BUILD_CONFIGURATION.txt \
    FFMPEG-NOTICE.md \
    FFMPEG-CHANGES.md \
    FFMPEG_CHANGES.diff \
    CORRESPONDING_SOURCE.sha256; do
    printf 'fixture %s\n' "$record" >"$package_root/$record"
done
printf 'fixture FFmpeg license overview\n' \
    >"$package_root/licenses/FFMPEG-LICENSE.md"
printf 'fixture LGPL 2.1 text\n' \
    >"$package_root/licenses/COPYING.LGPLv2.1"
(
    cd "$package_root"
    find . -type l -printf '%P -> %l\n' |
        sort >PRIVATE_FFMPEG_LINKS
)
plugin_sha=$(sha256sum "$plugin" | awk '{print $1}')
cat >"$package_root/manifest.env" <<EOF
RELEASE_VERSION=$version
CORRECTED_FFMPEG_TREE=d604f38ac50f82456829473174f11fce8414d457
FFMPEG_PARENT_COMMIT=8518599cd135ce3cbad903197e9573ed48fbd9fb
FFMPEG_PARENT_TREE=7625a1491cc175e3c230ba664b3fe3bfae1fec41
DEPENDENT_PR_HEAD=92cf6e8cf4a00ae9c63ab13a05f773c1a71611c7
DEPENDENT_PR_PATCH_SHA256=ec6f85bc87734ff20c60af537371fe8cbd89deadf62e2215d433f2b878e77852
DEPENDENT_PR_TREE=063c1cc21e685bad00f122b73cac39ca43871f0e
CORRECTION_PATCH_SHA256=79e74bc0a35d2efcc12971c0b9175bad2b60078367f3050f3ad0e524e93e83d1
CORRECTION_TREE=60b514fc33f88185e6dae66b0f7115bd103a196f
ISOLATION_PATCH_SHA256=caa96f4779be1adf4025b1eee1b85562ed6f02640b3f1bd8e960d124ef01294f
SOURCE_DATE_EPOCH=1778272411
CORRESPONDING_SOURCE_ARCHIVE=ffmpeg-steamos-eac3-7_1-source-d604f38ac50f82456829473174f11fce8414d457-r2.tar.gz
CORRESPONDING_SOURCE_SHA256=1111111111111111111111111111111111111111111111111111111111111111
BUILD_SUFFIX=$suffix
PLUGIN_RELATIVE_PATH=lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so
PLUGIN_SHA256=$plugin_sha
PROFILE_ID=output:hdmi-eac3-surround71
PROFILE_LABEL=Digital_Surround_7.1_HDMI_eARC_Dolby_Digital_Plus
INDEPENDENT_BITRATE_KBPS=768
DEPENDENT_BITRATE_KBPS=512
DEPENDENT_CHANMAP=0x1A00
EOF
printf 'archive checksum is replaced by the staging checksum\n' \
    >"$package_root/SHA256SUMS"

archive="$fixture/$top.tar.gz"
tar -C "$package_parent" -czf "$archive" "$top"
archive_sha=$(sha256sum "$archive" | awk '{print $1}')

# Reject a broad target root before creating any staging path.
if env EAC3_TEST_MODE=1 EAC3_71_HOME=/ bash "$STAGE" \
    --archive "$archive" --sha256 "$archive_sha" \
    --version "$version" >/dev/null 2>&1; then
    printf 'staging accepted the filesystem root as target home\n' >&2
    exit 1
fi

env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$archive" \
    --sha256 "$archive_sha" \
    --version "$version"

base="$target_home/.local/share/steamos-eac3-71"
release="$base/releases/$version"
if [[ ! -f $release/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so ]]; then
    printf 'staged plugin assertion failed for %q\n' \
        "$release/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so" >&2
    ls -ld "$release" "$release/lib" "$release/lib/alsa-lib" \
        "$release/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so" >&2
    exit 1
fi
[[ -L $base/candidate && $(readlink "$base/candidate") == "releases/$version" ]]
[[ -f $release/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so ]]
[[ -f $release/lib/private-ffmpeg/libavcodec${suffix}.so.62.30.100 ]]
[[ -L $release/lib/private-ffmpeg/libavcodec${suffix}.so.62 ]]
[[ -f $release/bin/pcm-eac3-71-selftest ]]
[[ -f $release/deploy/templates/hdmi-eac3-71.conf ]]
[[ -f $release/manifest.env ]]
[[ -f $release/SHA256SUMS ]]
(cd "$release" && sha256sum --check SHA256SUMS >/dev/null)
if find "$release" \( -type f -o -type d \) -perm /222 -print -quit |
   grep -q .; then
    printf 'staged release is writable\n' >&2
    exit 1
fi
cmp "$target_home/.asoundrc" "$fixture/asoundrc.before"
cmp "$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" \
    "$fixture/wireplumber.before"

# A trappable interruption immediately after candidate publication must never
# leave a dangling candidate by deleting its newly reachable release.
interrupt_version=0.2.5-test
interrupt_top="steamos-eac3-71-$interrupt_version"
cp -a "$package_root" "$package_parent/$interrupt_top"
interrupt_root="$package_parent/$interrupt_top"
sed -i "s/^RELEASE_VERSION=.*/RELEASE_VERSION=$interrupt_version/" \
    "$interrupt_root/manifest.env"
interrupt_archive="$fixture/$interrupt_top.tar.gz"
tar -C "$package_parent" -czf "$interrupt_archive" "$interrupt_top"
interrupt_sha=$(sha256sum "$interrupt_archive" | awk '{print $1}')
if env EAC3_TEST_MODE=1 \
    EAC3_71_TEST_FAIL_STEP=after-candidate-publish \
    EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$interrupt_archive" --sha256 "$interrupt_sha" \
    --version "$interrupt_version" >/dev/null 2>&1; then
    printf 'candidate-publication interruption unexpectedly succeeded\n' >&2
    exit 1
fi
interrupt_release="$base/releases/$interrupt_version"
[[ -L $base/candidate &&
   $(readlink "$base/candidate") == "releases/$interrupt_version" ]]
[[ -d $interrupt_release && ! -L $interrupt_release ]]
if find "$interrupt_release" \( -type f -o -type d \) \
    -perm /222 -print -quit | grep -q .; then
    printf 'candidate-publication interruption left a writable release\n' >&2
    exit 1
fi
env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$archive" --sha256 "$archive_sha" --version "$version" \
    >/dev/null
[[ -L $base/candidate && $(readlink "$base/candidate") == "releases/$version" ]]

# Supplied digest is mandatory. An identical immutable release may be adopted
# after a prior pointer-publication interruption, but it is never overwritten.
wrong_sha="0${archive_sha:1}"
[[ $wrong_sha != "$archive_sha" ]] || wrong_sha="1${archive_sha:1}"
if env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$archive" --sha256 "$wrong_sha" \
    --version 0.2.1-test >/dev/null 2>&1; then
    printf 'staging accepted the wrong explicit archive checksum\n' >&2
    exit 1
fi
release_sha_before=$(sha256sum "$release/SHA256SUMS")
release_inode_before=$(stat -c '%d:%i' "$release")
unlink "$base/candidate"
env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$archive" --sha256 "$archive_sha" \
    --version "$version"
[[ $(sha256sum "$release/SHA256SUMS") == "$release_sha_before" ]]
[[ $(stat -c '%d:%i' "$release") == "$release_inode_before" ]]
[[ -L $base/candidate && $(readlink "$base/candidate") == "releases/$version" ]]

# A same-version release with any mode/content/topology drift cannot be
# adopted or overwritten.
chmod u+w "$release"
chmod u+w "$release/manifest.env"
printf '\n' >>"$release/manifest.env"
chmod a-w "$release/manifest.env" "$release"
if env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$archive" --sha256 "$archive_sha" \
    --version "$version" >/dev/null 2>&1; then
    printf 'staging adopted or overwrote a changed same-version release\n' >&2
    exit 1
fi
# Restore the fixture release from the still-verified archive for later cases.
chmod u+w "$release" "$release/manifest.env"
sed -i '${/^$/d;}' "$release/manifest.env"
chmod a-w "$release/manifest.env" "$release"

# Reject an archive whose symlink escapes the private FFmpeg directory.
escape_version=0.2.2-test
escape_top="steamos-eac3-71-$escape_version"
cp -a "$package_root" "$package_parent/$escape_top"
sed -i "s/^RELEASE_VERSION=.*/RELEASE_VERSION=$escape_version/" \
    "$package_parent/$escape_top/manifest.env"
unlink "$package_parent/$escape_top/lib/private-ffmpeg/libavcodec${suffix}.so.62"
ln -s ../../outside \
    "$package_parent/$escape_top/lib/private-ffmpeg/libavcodec${suffix}.so.62"
escape_archive="$fixture/$escape_top.tar.gz"
tar -C "$package_parent" -czf "$escape_archive" "$escape_top"
escape_sha=$(sha256sum "$escape_archive" | awk '{print $1}')
if env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$escape_archive" --sha256 "$escape_sha" \
    --version "$escape_version" >/dev/null 2>&1; then
    printf 'staging accepted an escaping private-library symlink\n' >&2
    exit 1
fi

# Keep a real suffixed libavutil in the package but remove its SONAME links.
# Static ELF auditing still passes; loader resolution must reject the omitted
# transitive dependency before the release is moved into place.
missing_version=0.2.4-test
missing_top="steamos-eac3-71-$missing_version"
cp -a "$package_root" "$package_parent/$missing_top"
missing_root="$package_parent/$missing_top"
sed -i "s/^RELEASE_VERSION=.*/RELEASE_VERSION=$missing_version/" \
    "$missing_root/manifest.env"
unlink "$missing_root/lib/private-ffmpeg/libavutil${suffix}.so.60"
missing_archive="$fixture/$missing_top.tar.gz"
tar -C "$package_parent" -czf "$missing_archive" "$missing_top"
missing_sha=$(sha256sum "$missing_archive" | awk '{print $1}')
if env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$missing_archive" --sha256 "$missing_sha" \
    --version "$missing_version" >/dev/null 2>&1; then
    printf 'staging accepted an unresolved transitive private library\n' >&2
    exit 1
fi

# Reject a plugin with a non-isolated RUNPATH even when the archive digest
# and manifest plugin digest are internally consistent.
bad_version=0.2.3-test
bad_top="steamos-eac3-71-$bad_version"
cp -a "$package_root" "$package_parent/$bad_top"
bad_root="$package_parent/$bad_top"
sed -i "s/^RELEASE_VERSION=.*/RELEASE_VERSION=$bad_version/" \
    "$bad_root/manifest.env"
cc -shared -fPIC "$fixture/src/plugin.c" \
    -L"$bad_root/lib/private-ffmpeg" -Wl,--no-as-needed \
    -Wl,-l:"libavcodec${suffix}.so.62" \
    -Wl,-l:"libavutil${suffix}.so.60" \
    -Wl,--enable-new-dtags -Wl,-rpath,/tmp/not-private \
    -o "$bad_root/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so"
bad_plugin_sha=$(sha256sum \
    "$bad_root/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so" |
    awk '{print $1}')
sed -i "s/^PLUGIN_SHA256=.*/PLUGIN_SHA256=$bad_plugin_sha/" \
    "$bad_root/manifest.env"
bad_archive="$fixture/$bad_top.tar.gz"
tar -C "$package_parent" -czf "$bad_archive" "$bad_top"
bad_sha=$(sha256sum "$bad_archive" | awk '{print $1}')
if env EAC3_TEST_MODE=1 EAC3_71_HOME="$target_home" bash "$STAGE" \
    --archive "$bad_archive" --sha256 "$bad_sha" \
    --version "$bad_version" >/dev/null 2>&1; then
    printf 'staging accepted a plugin with a non-private RUNPATH\n' >&2
    exit 1
fi

# Exercise the real boundary that previously drifted: activate the exact
# immutable release produced by the staging script, then restore 5.1 without
# a runtime reload. This binds package topology to activation expectations.
printf '%s\n' 'speakers                [0x4f] FL/FR LFE FC RL/RR RLC/RRC' \
    >>"$root/proc/asound/card0/eld#0.0"
runtime="$fixture/runtime"
mkdir -p "$runtime"
printf '%s\n' output:hdmi-eac3-surround >"$runtime/active_profile"
printf '%s\n' alsa_output.pci-0000_03_00.1.hdmi-eac3-surround \
    >"$runtime/default_sink"
printf '%s\n' \
    alsa_output.pci-0000_03_00.1.hdmi-eac3-surround \
    alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71 \
    >"$runtime/sinks"
"${run_env[@]}" EAC3_71_TEST_RUNTIME_DIR="$runtime" \
    "$DEPLOY_DIR/activate-7.1.sh"
"${run_env[@]}" EAC3_71_TEST_RUNTIME_DIR="$runtime" \
    "$DEPLOY_DIR/verify-7.1.sh" --installed
"${run_env[@]}" EAC3_71_TEST_RUNTIME_DIR="$runtime" \
    "$DEPLOY_DIR/deactivate-7.1.sh"
"${run_env[@]}" "$DEPLOY_DIR/verify.sh" --installed
cmp "$target_home/.asoundrc" "$fixture/asoundrc.before"
cmp "$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" \
    "$fixture/wireplumber.before"

env EAC3_71_HOME="$target_home" bash "$UNSTAGE"
[[ ! -e $base/candidate && ! -L $base/candidate ]]
[[ -d $release ]]
cmp "$target_home/.asoundrc" "$fixture/asoundrc.before"
cmp "$target_home/.config/wireplumber/wireplumber.conf.d/99-steamos-eac3.conf" \
    "$fixture/wireplumber.before"

# Unstage is idempotent and refuses a non-symlink candidate.
env EAC3_71_HOME="$target_home" bash "$UNSTAGE"
if env EAC3_71_HOME=/ bash "$UNSTAGE" >/dev/null 2>&1; then
    printf 'unstage accepted the filesystem root as target home\n' >&2
    exit 1
fi
mkdir "$base/candidate"
if env EAC3_71_HOME="$target_home" bash "$UNSTAGE" >/dev/null 2>&1; then
    printf 'unstage accepted a non-symlink candidate path\n' >&2
    exit 1
fi
rmdir "$base/candidate"
ln -s ../../outside "$base/candidate"
if env EAC3_71_HOME="$target_home" bash "$UNSTAGE" >/dev/null 2>&1; then
    printf 'unstage accepted a candidate pointer outside the release tree\n' >&2
    exit 1
fi

printf 'DD+ 7.1 dormant candidate deployment: ok\n'
