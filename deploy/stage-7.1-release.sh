#!/usr/bin/env bash
# Verify and stage a complete DD+ 7.1 release without activating audio.

set -o errexit
set -o nounset
set -o pipefail

target_home=${EAC3_71_HOME:-${HOME:?HOME is not set}}
archive=
expected_sha256=
version=
work=
package_root=
link_temp=
release_preexisting=0
release_created=0
expected_ffmpeg_parent=8518599cd135ce3cbad903197e9573ed48fbd9fb
expected_ffmpeg_parent_tree=7625a1491cc175e3c230ba664b3fe3bfae1fec41
expected_dependent_head=92cf6e8cf4a00ae9c63ab13a05f773c1a71611c7
expected_dependent_patch_sha=ec6f85bc87734ff20c60af537371fe8cbd89deadf62e2215d433f2b878e77852
expected_dependent_tree=063c1cc21e685bad00f122b73cac39ca43871f0e
expected_correction_patch_sha=79e74bc0a35d2efcc12971c0b9175bad2b60078367f3050f3ad0e524e93e83d1
expected_correction_tree=60b514fc33f88185e6dae66b0f7115bd103a196f
expected_isolation_patch_sha=caa96f4779be1adf4025b1eee1b85562ed6f02640b3f1bd8e960d124ef01294f
expected_corrected_tree=d604f38ac50f82456829473174f11fce8414d457

usage() {
    printf 'usage: %s --archive PATH --sha256 HEX --version VERSION\n' "$0" >&2
}

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$1" | awk '{print $1}'
    else
        shasum -a 256 -- "$1" | awk '{print $1}'
    fi
}

manifest_value() {
    local key=$1
    local manifest=$2

    awk -v key="$key" '
        index($0, key "=") == 1 {
            count++
            value = substr($0, length(key) + 2)
        }
        END {
            if (count != 1 || value == "")
                exit 1
            print value
        }
    ' "$manifest"
}

validate_managed_candidate() {
    local leaf target

    [[ ! -e $candidate || -L $candidate ]] ||
        die "candidate path is not a symlink: $candidate"
    [[ -L $candidate ]] || return 0
    target=$(readlink "$candidate")
    if [[ $target =~ ^releases/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        return 0
    fi
    if [[ $target == "$base/releases/"* ]]; then
        leaf=${target#"$base/releases/"}
        [[ $leaf =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && return 0
    fi
    die "candidate points outside the managed release tree: $target"
}

expected_private_version_node() {
    case $(basename "$1") in
        libavcodec*) printf '%s\n' LIBAVCODEC_STEAMOS_EAC3_7_1_62 ;;
        libavdevice*) printf '%s\n' LIBAVDEVICE_STEAMOS_EAC3_7_1_62 ;;
        libavfilter*) printf '%s\n' LIBAVFILTER_STEAMOS_EAC3_7_1_11 ;;
        libavformat*) printf '%s\n' LIBAVFORMAT_STEAMOS_EAC3_7_1_62 ;;
        libavutil*) printf '%s\n' LIBAVUTIL_STEAMOS_EAC3_7_1_60 ;;
        libswresample*) printf '%s\n' LIBSWRESAMPLE_STEAMOS_EAC3_7_1_6 ;;
        libswscale*) printf '%s\n' LIBSWSCALE_STEAMOS_EAC3_7_1_9 ;;
        *) return 1 ;;
    esac
}

audit_consumer_versions() {
    local elf=$1 version_info
    version_info=$(readelf --version-info "$elf") ||
        die "cannot read symbol versions: $elf"
    grep -Fq 'LIBAVCODEC_STEAMOS_EAC3_7_1_62' <<<"$version_info" ||
        die "ELF lacks private libavcodec symbol requirements: $elf"
    grep -Fq 'LIBAVUTIL_STEAMOS_EAC3_7_1_60' <<<"$version_info" ||
        die "ELF lacks private libavutil symbol requirements: $elf"
    if grep -Eq 'Name: (LIBAVCODEC_(61|62)|LIBAVUTIL_(59|60))([[:space:]]|$)' \
        <<<"$version_info"; then
        die "ELF still requires a stock FFmpeg symbol namespace: $elf"
    fi
}

audit_elf() {
    local elf=$1
    local expected_runpath=$2
    local dynamic needed runpath soname expected_node version_info

    dynamic=$(readelf -dW "$elf") || die "cannot read ELF dynamic section: $elf"
    if grep -E '\(RPATH\)' <<<"$dynamic" >/dev/null; then
        die "ELF uses legacy RPATH instead of isolated RUNPATH: $elf"
    fi
    runpath=$(sed -n 's/.*RUNPATH.*\[\([^]]*\)\].*/\1/p' <<<"$dynamic")
    [[ $runpath == "$expected_runpath" ]] ||
        die "unexpected RUNPATH in $elf: $runpath"

    while IFS= read -r needed; do
        case $needed in
            libav*.so*|libsw*.so*)
                [[ $needed == *"$build_suffix"* ]] ||
                    die "ELF needs unsuffixed FFmpeg library $needed: $elf"
                ;;
        esac
    done < <(sed -n 's/.*Shared library: \[\([^]]*\)\].*/\1/p' <<<"$dynamic")

    case $(basename "$elf") in
        libav*.so*|libsw*.so*)
            soname=$(sed -n 's/.*SONAME.*\[\([^]]*\)\].*/\1/p' <<<"$dynamic")
            [[ -n $soname && $soname == *"$build_suffix"* ]] ||
                die "private FFmpeg library has an unsuffixed SONAME: $elf"
            expected_node=$(expected_private_version_node "$elf") ||
                die "unknown private FFmpeg library family: $elf"
            version_info=$(readelf --version-info "$elf") ||
                die "cannot read private FFmpeg symbol versions: $elf"
            grep -Fq "Name: $expected_node" <<<"$version_info" ||
                die "private FFmpeg library lacks $expected_node: $elf"
            if grep -Eq 'Name: (LIBAVCODEC_62|LIBAVDEVICE_62|LIBAVFILTER_11|LIBAVFORMAT_62|LIBAVUTIL_60|LIBSWRESAMPLE_6|LIBSWSCALE_9)([[:space:]]|$)' \
                <<<"$version_info"; then
                die "private FFmpeg library defines a stock symbol namespace: $elf"
            fi
            ;;
    esac
}

audit_resolution() {
    local elf=$1
    local ldd_output needed resolved found

    ldd_output=$(env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT \
        ldd -- "$elf") ||
        die "dynamic loader resolution failed: $elf"
    if grep -F 'not found' <<<"$ldd_output" >/dev/null; then
        die "dynamic loader reports an unresolved dependency: $elf"
    fi

    found=0
    while IFS=$'\t' read -r needed resolved; do
        case $needed in
            libav*.so*|libsw*.so*)
                [[ $needed == *"$build_suffix"* ]] ||
                    die "ELF resolves an unsuffixed FFmpeg library $needed: $elf"
                [[ -n $resolved ]] ||
                    die "dynamic loader did not resolve $needed: $elf"
                resolved=$(readlink -f -- "$resolved") ||
                    die "cannot canonicalize resolved dependency: $needed"
                [[ $resolved == "$package_root/lib/private-ffmpeg/"* ]] ||
                    die "FFmpeg dependency resolved outside private-ffmpeg: $needed -> $resolved"
                [[ -f $resolved ]] ||
                    die "resolved private FFmpeg dependency is not a file: $resolved"
                found=$((found + 1))
                ;;
        esac
    done < <(awk '
        $1 ~ /^lib(av|sw).*\.so/ {
            if ($2 == "=>")
                print $1 "\t" $3
            else
                print $1 "\t"
        }
    ' <<<"$ldd_output")
    ((found > 0)) || die "ELF has no resolved private FFmpeg dependency: $elf"
}

while (($#)); do
    case $1 in
        --archive)
            (($# >= 2)) || { usage; exit 2; }
            archive=$2
            shift 2
            ;;
        --sha256)
            (($# >= 2)) || { usage; exit 2; }
            expected_sha256=$2
            shift 2
            ;;
        --version)
            (($# >= 2)) || { usage; exit 2; }
            version=$2
            shift 2
            ;;
        *)
            usage
            exit 2
            ;;
    esac
done

[[ -f $archive && ! -L $archive ]] ||
    die "archive is not a regular non-symlink file: $archive"
[[ $expected_sha256 =~ ^[A-Fa-f0-9]{64}$ ]] ||
    die 'expected SHA-256 must contain exactly 64 hexadecimal characters'
[[ $version =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
    die "unsafe or empty version: $version"
[[ $target_home == /* && $target_home != / && \
   $target_home != *$'\n'* && $target_home != *$'\r'* && \
   $target_home != *\'* && $target_home != *\"* && \
   $target_home != *\\* ]] ||
    die "unsafe or broad target home: $target_home"
IFS=/ read -r -a home_components <<<"${target_home#/}"
for component in "${home_components[@]}"; do
    [[ -n $component && $component != . && $component != .. ]] ||
        die "target home contains an unsafe path component: $target_home"
done

for tool in awk basename chmod cmp dirname env file find grep install ldd ln \
    mktemp mv readelf readlink sed sort tar uniq unlink wc xargs; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done
if ! command -v sha256sum >/dev/null 2>&1 &&
   ! command -v shasum >/dev/null 2>&1; then
    die 'missing SHA-256 tool (sha256sum or shasum)'
fi

actual_sha256=$(sha256_file "$archive")
[[ ${actual_sha256,,} == ${expected_sha256,,} ]] ||
    die "release archive SHA-256 mismatch: $archive"

base="$target_home/.local/share/steamos-eac3-71"
releases="$base/releases"
release="$releases/$version"
candidate="$base/candidate"
top="steamos-eac3-71-$version"

if [[ -e $release || -L $release ]]; then
    [[ -d $release && ! -L $release ]] ||
        die "existing release path is not a real directory: $release"
    release_preexisting=1
fi
validate_managed_candidate

install -d -m 0755 "$releases"
work=$(mktemp -d "$releases/.stage.XXXXXX")
cleanup() {
    if [[ -n ${link_temp:-} && -L $link_temp ]]; then
        unlink "$link_temp"
    fi
    if [[ ${release_created:-0} == 1 &&
          -n ${release:-} && $release == "$releases/"* &&
          -d $release && ! -L $release ]]; then
        find "$release" -type d -exec chmod u+w {} + 2>/dev/null || true
        find "$release" -depth -delete 2>/dev/null || true
    fi
    if [[ -n ${work:-} && $work == "$releases/.stage."* && -d $work ]]; then
        find "$work" -type d -exec chmod u+w {} + 2>/dev/null || true
        find "$work" -depth -delete
    fi
}
trap cleanup EXIT

archive_list="$work/archive.list"
tar -tzf "$archive" >"$archive_list"
[[ -s $archive_list ]] || die 'release archive is empty'

while IFS= read -r entry; do
    entry=${entry%/}
    [[ -n $entry ]] || die 'release archive contains an empty path'
    [[ $entry =~ ^[A-Za-z0-9._+:/-]+$ ]] ||
        die "release archive contains an unsafe path: $entry"
    [[ $entry == "$top" || $entry == "$top/"* ]] ||
        die "release archive has an unexpected top-level path: $entry"
    IFS=/ read -r -a components <<<"$entry"
    for component in "${components[@]}"; do
        [[ -n $component && $component != . && $component != .. ]] ||
            die "release archive contains path traversal: $entry"
    done
done <"$archive_list"
if [[ -n $(sort "$archive_list" | uniq -d) ]]; then
    die 'release archive contains duplicate paths'
fi

tar --no-same-owner --no-same-permissions -xzf "$archive" -C "$work"
package_root="$work/$top"
[[ -d $package_root && ! -L $package_root ]] ||
    die "release archive lacks expected top-level directory: $top"
if find "$package_root" ! -type f ! -type d ! -type l -print -quit |
   grep -q .; then
    die 'release archive contains a special file'
fi

while IFS= read -r -d '' link; do
    [[ $link == "$package_root/lib/private-ffmpeg/"* ]] ||
        die "release symlink is outside private-ffmpeg: $link"
    target=$(readlink "$link")
    [[ $target =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] ||
        die "private-ffmpeg symlink has an unsafe target: $target"
    [[ -e $(dirname "$link")/$target ]] ||
        die "private-ffmpeg symlink target is missing: $link -> $target"
done < <(find "$package_root" -type l -print0)

recorded_links="$package_root/PRIVATE_FFMPEG_LINKS"
actual_links="$work/package.links.actual"
[[ -f $recorded_links && ! -L $recorded_links ]] ||
    die 'release lacks PRIVATE_FFMPEG_LINKS'
while IFS= read -r -d '' link; do
    relative=${link#"$package_root/"}
    printf '%s -> %s\n' "$relative" "$(readlink "$link")"
done < <(find "$package_root" -type l -print0) | sort >"$actual_links"
cmp "$recorded_links" "$actual_links" >/dev/null ||
    die 'release private-library symlink topology differs from its manifest'

manifest="$package_root/manifest.env"
plugin_rel=lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so
plugin="$package_root/$plugin_rel"
selftest="$package_root/bin/pcm-eac3-71-selftest"
[[ -f $manifest && ! -L $manifest ]] || die 'release manifest.env is missing'
while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[A-Z0-9_]+=[A-Za-z0-9_./:+-]+$ ]] ||
        die "manifest.env contains an unsafe line: $line"
done <"$manifest"

manifest_version=$(manifest_value RELEASE_VERSION "$manifest") ||
    die 'manifest has no unique RELEASE_VERSION'
manifest_plugin=$(manifest_value PLUGIN_RELATIVE_PATH "$manifest") ||
    die 'manifest has no unique PLUGIN_RELATIVE_PATH'
manifest_plugin_sha=$(manifest_value PLUGIN_SHA256 "$manifest") ||
    die 'manifest has no unique PLUGIN_SHA256'
build_suffix=$(manifest_value BUILD_SUFFIX "$manifest") ||
    die 'manifest has no unique BUILD_SUFFIX'
[[ $manifest_version == "$version" ]] || die 'manifest release version mismatch'
[[ $manifest_plugin == "$plugin_rel" ]] || die 'manifest plugin path mismatch'
[[ $manifest_plugin_sha =~ ^[A-Fa-f0-9]{64}$ ]] ||
    die 'manifest plugin SHA-256 is malformed'
[[ $build_suffix == -steamos-eac3-7_1 ]] || die 'manifest build suffix mismatch'
if [[ ${EAC3_TEST_MODE:-0} != 1 ]]; then
    [[ $version == "0.2.0-${manifest_plugin_sha:0:12}-r2" ]] ||
        die 'release version does not bind the plugin digest and r2 package revision'
fi
for expected_identity in \
    "FFMPEG_PARENT_COMMIT=$expected_ffmpeg_parent" \
    "FFMPEG_PARENT_TREE=$expected_ffmpeg_parent_tree" \
    "DEPENDENT_PR_HEAD=$expected_dependent_head" \
    "DEPENDENT_PR_TREE=$expected_dependent_tree" \
    "CORRECTION_TREE=$expected_correction_tree" \
    "CORRECTED_FFMPEG_TREE=$expected_corrected_tree"; do
    identity_key=${expected_identity%%=*}
    identity_expected=${expected_identity#*=}
    identity=$(manifest_value "$identity_key" "$manifest") ||
        die "manifest has no unique $identity_key"
    [[ $identity == "$identity_expected" ]] ||
        die "manifest $identity_key does not match the locked source identity"
done
for expected_patch in \
    "DEPENDENT_PR_PATCH_SHA256=$expected_dependent_patch_sha" \
    "CORRECTION_PATCH_SHA256=$expected_correction_patch_sha" \
    "ISOLATION_PATCH_SHA256=$expected_isolation_patch_sha"; do
    patch_key=${expected_patch%%=*}
    patch_expected=${expected_patch#*=}
    patch_sha=$(manifest_value "$patch_key" "$manifest") ||
        die "manifest has no unique $patch_key"
    [[ $patch_sha == "$patch_expected" ]] ||
        die "manifest $patch_key does not match the locked patch digest"
done
[[ $(manifest_value PROFILE_ID "$manifest") == output:hdmi-eac3-surround71 ]] ||
    die 'manifest profile ID mismatch'
[[ $(manifest_value INDEPENDENT_BITRATE_KBPS "$manifest") == 768 ]] ||
    die 'manifest independent bitrate mismatch'
[[ $(manifest_value DEPENDENT_BITRATE_KBPS "$manifest") == 512 ]] ||
    die 'manifest dependent bitrate mismatch'
[[ $(manifest_value DEPENDENT_CHANMAP "$manifest") == 0x1A00 ]] ||
    die 'manifest dependent channel map mismatch'
[[ $(manifest_value SOURCE_DATE_EPOCH "$manifest") == 1778272411 ]] ||
    die 'manifest source date epoch mismatch'
[[ $(manifest_value CORRESPONDING_SOURCE_ARCHIVE "$manifest") == \
   "ffmpeg-steamos-eac3-7_1-source-${expected_corrected_tree}-r2.tar.gz" ]] ||
    die 'manifest corresponding-source filename mismatch'
source_sha=$(manifest_value CORRESPONDING_SOURCE_SHA256 "$manifest") ||
    die 'manifest has no unique corresponding-source SHA-256'
[[ $source_sha =~ ^[0-9a-f]{64}$ ]] ||
    die 'manifest corresponding-source SHA-256 is malformed'

[[ -f $plugin && ! -L $plugin ]] || die "release plugin is missing: $plugin_rel"
[[ ${manifest_plugin_sha,,} == $(sha256_file "$plugin") ]] ||
    die 'release plugin does not match manifest SHA-256'
[[ -f $selftest && ! -L $selftest ]] ||
    die 'release self-test executable is missing'
for release_record in \
    BUILD_PROVENANCE.env \
    FFMPEG_BUILD_CONFIGURATION.txt \
    FFMPEG-NOTICE.md \
    FFMPEG-CHANGES.md \
    FFMPEG_CHANGES.diff \
    CORRESPONDING_SOURCE.sha256 \
    licenses/FFMPEG-LICENSE.md \
    licenses/COPYING.LGPLv2.1; do
    [[ -f $package_root/$release_record && ! -L $package_root/$release_record ]] ||
        die "release compliance/provenance record is missing: $release_record"
done
for template in \
    deploy/templates/hdmi-eac3-71.conf \
    deploy/templates/asoundrc.7.1.block.in \
    deploy/templates/99-steamos-eac3-71.conf.in; do
    [[ -f $package_root/$template && ! -L $package_root/$template ]] ||
        die "release template is missing: $template"
done

codec_count=$(find "$package_root/lib/private-ffmpeg" -type f \
    -name "libavcodec${build_suffix}.so.*" | wc -l)
util_count=$(find "$package_root/lib/private-ffmpeg" -type f \
    -name "libavutil${build_suffix}.so.*" | wc -l)
((codec_count == 1 && util_count == 1)) ||
    die 'release must contain exactly one private codec and one private util DSO'
expected_links="$work/expected.private.links"
cat >"$expected_links" <<'EOF'
lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62 -> libavcodec-steamos-eac3-7_1.so.62.30.100
lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so.60 -> libavutil-steamos-eac3-7_1.so.60.30.100
EOF
cmp "$expected_links" "$recorded_links" >/dev/null ||
    die 'release does not contain the exact two private FFmpeg SONAME links'
private_listing="$work/private-runtime.list"
while IFS= read -r -d '' runtime_file; do
    printf '%s\n' "${runtime_file##*/}"
done < <(
    find "$package_root/lib/private-ffmpeg" -mindepth 1 -maxdepth 1 \
        \( -type f -o -type l \) -print0
) | sort >"$private_listing"
cat >"$work/private-runtime.expected" <<'EOF'
libavcodec-steamos-eac3-7_1.so.62
libavcodec-steamos-eac3-7_1.so.62.30.100
libavutil-steamos-eac3-7_1.so.60
libavutil-steamos-eac3-7_1.so.60.30.100
EOF
cmp "$work/private-runtime.expected" "$private_listing" >/dev/null ||
    die 'release private FFmpeg runtime is not the exact two-library allowlist'

audit_elf "$plugin" '$ORIGIN/../private-ffmpeg'
audit_consumer_versions "$plugin"
plugin_dynamic=$(readelf -dW "$plugin")
grep -F "Shared library: [libavcodec${build_suffix}.so." \
    <<<"$plugin_dynamic" >/dev/null || die 'plugin lacks private libavcodec NEEDED'
grep -F "Shared library: [libavutil${build_suffix}.so." \
    <<<"$plugin_dynamic" >/dev/null || die 'plugin lacks private libavutil NEEDED'
readelf -Ws "$plugin" | grep -F '_snd_pcm_steamos_eac3_7_1_open' >/dev/null ||
    die 'plugin does not export _snd_pcm_steamos_eac3_7_1_open'

while IFS= read -r -d '' elf; do
    file -b -- "$elf" | grep -q ELF || continue
    case $elf in
        "$plugin") ;;
        "$package_root/lib/private-ffmpeg/"*)
            audit_elf "$elf" '$ORIGIN:$ORIGIN/../lib'
            ;;
        "$package_root/bin/"*)
            audit_elf "$elf" '$ORIGIN/../lib/private-ffmpeg'
            ;;
        *) die "unexpected ELF outside the private runtime tree: $elf" ;;
    esac
done < <(find "$package_root" -type f -print0)

audit_consumer_versions "$selftest"

audit_resolution "$plugin"
audit_resolution "$selftest"
env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT "$selftest" >/dev/null ||
    die 'packaged DD+ 7.1 self-test failed'

generated_sums="$work/SHA256SUMS"
if command -v sha256sum >/dev/null 2>&1; then
    (
        cd "$package_root"
        find . -type f ! -name SHA256SUMS -print0 |
            sort -z | xargs -0 sha256sum
    ) >"$generated_sums"
else
    (
        cd "$package_root"
        find . -type f ! -name SHA256SUMS -print0 |
            sort -z | xargs -0 shasum -a 256
    ) >"$generated_sums"
fi
install -m 0444 "$generated_sums" "$package_root/SHA256SUMS"
if command -v sha256sum >/dev/null 2>&1; then
    (cd "$package_root" && sha256sum --check SHA256SUMS >/dev/null)
else
    (cd "$package_root" && shasum -a 256 --check SHA256SUMS >/dev/null)
fi

find "$package_root" -type f -exec chmod a-w {} +
if ((release_preexisting == 1)); then
    find "$package_root" -type d -exec chmod a-w {} +
    existing_sums="$work/existing.SHA256SUMS"
    existing_links="$work/existing.links"
    package_links="$work/package.links"
    existing_modes="$work/existing.modes"
    package_modes="$work/package.modes"
    if find "$release" ! -type f ! -type d ! -type l -print -quit |
       grep -q .; then
        die 'existing same-version release contains a special file'
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        (
            cd "$release"
            find . -type f ! -name SHA256SUMS -print0 |
                sort -z | xargs -0 sha256sum
        ) >"$existing_sums"
    else
        (
            cd "$release"
            find . -type f ! -name SHA256SUMS -print0 |
                sort -z | xargs -0 shasum -a 256
        ) >"$existing_sums"
    fi
    (
        cd "$release"
        find . -type l -printf '%P -> %l\n' | sort
    ) >"$existing_links"
    (
        cd "$package_root"
        find . -type l -printf '%P -> %l\n' | sort
    ) >"$package_links"
    (
        cd "$release"
        find . \( -type f -o -type d \) -printf '%y %m %P\n' | sort
    ) >"$existing_modes"
    (
        cd "$package_root"
        find . \( -type f -o -type d \) -printf '%y %m %P\n' | sort
    ) >"$package_modes"
    cmp "$package_root/SHA256SUMS" "$release/SHA256SUMS" >/dev/null &&
        cmp "$generated_sums" "$existing_sums" >/dev/null &&
        cmp "$package_links" "$existing_links" >/dev/null &&
        cmp "$package_modes" "$existing_modes" >/dev/null ||
        die 'existing same-version release is not byte/topology/mode identical to the verified archive'
    [[ -x $release/bin/pcm-eac3-71-selftest ]] ||
        die 'existing same-version release self-test is not executable'
    if find "$release" \( -type f -o -type d \) -perm /222 -print -quit |
       grep -q .; then
        die 'existing same-version release is writable'
    fi
    printf 'adopted identical pre-existing immutable release: %s\n' "$release"
else
    # Linux requires write permission on a directory whose parent changes
    # during rename because its `..` entry is updated. Keep directories
    # owner-writable until after the cross-parent atomic publish, while all
    # regular release files are already immutable.
    mv -T -- "$package_root" "$release"
    release_created=1
    package_root=
    find "$release" -type d -exec chmod a-w {} +
fi

link_temp="$base/.candidate.$$.tmp"
ln -s "releases/$version" "$link_temp"
validate_managed_candidate
# Once candidate publication is attempted, retaining an immutable orphan on a
# failed rename is safer than letting cleanup delete a release that may already
# have become reachable. Identical orphan releases are safely adoptable later.
release_created=0
mv -Tf -- "$link_temp" "$candidate"
if [[ ${EAC3_TEST_MODE:-0} == 1 &&
      ${EAC3_71_TEST_FAIL_STEP:-} == after-candidate-publish ]]; then
    die 'injected failure after candidate publication'
fi
link_temp=

printf 'staged verified dormant DD+ 7.1 candidate: %s\n' "$release"
printf 'runtime configuration and audio services were not changed\n'
