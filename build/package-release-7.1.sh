#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
project_root="$(cd -- "${script_dir}/.." && pwd -P)"
repository_root="$project_root"
# shellcheck source=../ffmpeg-private/sources.lock
source "${project_root}/ffmpeg-private/sources.lock"

version=${1:-}
build_root="${project_root}/.build/eac3-71/${CORRECTED_TREE}"
artifact_dir=${ARTIFACT_DIR:-"${repository_root}/artifacts"}
source_name="ffmpeg-steamos-eac3-7_1-source-${CORRECTED_TREE}-${SOURCE_BUNDLE_REVISION}.tar.gz"
source_package_name=${source_name%.tar.gz}
source_archive=${FFMPEG_SOURCE_ARCHIVE:-"${repository_root}/artifacts/${source_name}"}
stage=

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

cleanup() {
    if [[ -n ${stage:-} &&
          $stage == "${TMPDIR:-/tmp}/steamos-eac3-71-package."* &&
          -d $stage ]]; then
        find "$stage" -depth -delete
    fi
}
trap cleanup EXIT

[[ $version =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] || {
    printf 'usage: %s VERSION\n' "$0" >&2
    exit 2
}
for tool in cmp find git python3 readlink sort tar; do
    command -v "$tool" >/dev/null 2>&1 || {
        printf 'missing release-package tool: %s\n' "$tool" >&2
        exit 1
    }
done
for required_build_file in \
    SHA256SUMS \
    PRIVATE_FFMPEG_LINKS \
    BUILD_PROVENANCE.env \
    FFMPEG_BUILD_CONFIGURATION.txt \
    bin/pcm-eac3-71-selftest \
    lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so; do
    [[ -f $build_root/$required_build_file &&
       ! -L $build_root/$required_build_file ]] || {
        printf 'missing locked DD+ 7.1 build file: %s\n' \
            "$build_root/$required_build_file" >&2
        exit 1
    }
done
[[ -f $build_root/SHA256SUMS ]] || {
    printf 'missing locked DD+ 7.1 build: %s\n' "$build_root" >&2
    exit 1
}
stage=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-71-package.XXXXXX")
[[ -f $source_archive && ! -L $source_archive &&
   -f $source_archive.sha256 && ! -L $source_archive.sha256 ]] || {
    printf 'missing verified corresponding-source archive: %s\n' "$source_archive" >&2
    exit 1
}
read -r recorded_source_sha recorded_source_name extra \
    <"$source_archive.sha256"
[[ $recorded_source_sha =~ ^[0-9a-f]{64}$ &&
   $recorded_source_name == "$source_name" && -z ${extra:-} &&
   $(basename "$source_archive") == "$source_name" &&
   $(sha256_file "$source_archive") == "$recorded_source_sha" ]] || {
    printf 'corresponding-source checksum sidecar is invalid\n' >&2
    exit 1
}

# A sidecar beside an archive is not an independent identity proof. Extract the
# supplied bundle without following links, then reconstruct its FFmpeg Git tree
# and compare its reproducibility inputs with this checkout's immutable locks.
source_verify="$stage/source-verify"
mkdir -m 0755 "$source_verify"
python3 - "$source_archive" "$source_verify" "$source_package_name" <<'PY'
from pathlib import Path, PurePosixPath
import os
import shutil
import sys
import tarfile

archive_path, destination_text, expected_root = sys.argv[1:]
destination = Path(destination_text).resolve(strict=True)

with tarfile.open(archive_path, mode="r:gz") as archive:
    members = archive.getmembers()
    names = set()
    for member in members:
        path = PurePosixPath(member.name)
        if (path.is_absolute() or not path.parts or path.parts[0] != expected_root
                or any(part in ("", ".", "..") for part in path.parts)):
            raise SystemExit(f"unsafe corresponding-source member: {member.name!r}")
        if member.name in names:
            raise SystemExit(f"duplicate corresponding-source member: {member.name!r}")
        names.add(member.name)
        if not (member.isdir() or member.isreg()):
            raise SystemExit(
                f"unsupported corresponding-source member type: {member.name!r}"
            )

    for member in sorted(members, key=lambda item: (len(PurePosixPath(item.name).parts), item.name)):
        target = destination.joinpath(*PurePosixPath(member.name).parts)
        if member.isdir():
            target.mkdir(mode=0o755, parents=True, exist_ok=True)
            os.chmod(target, 0o755)
            continue
        target.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        source = archive.extractfile(member)
        if source is None:
            raise SystemExit(
                f"could not read corresponding-source member: {member.name!r}"
            )
        with source, target.open("xb") as output:
            shutil.copyfileobj(source, output)
        os.chmod(target, 0o755 if member.mode & 0o111 else 0o644)
PY
verified_source_root="$source_verify/$source_package_name"
[[ -f $verified_source_root/ffmpeg/COPYING.LGPLv2.1 &&
   -f $verified_source_root/ffmpeg/LICENSE.md &&
   -s $verified_source_root/FFMPEG_CHANGES.diff &&
   -f $verified_source_root/FFMPEG_BUILD_CONFIGURATION.txt &&
   -f $verified_source_root/reproducibility/ffmpeg-private/sources.lock &&
   -f $verified_source_root/reproducibility/ffmpeg-private/configure-flags.sh &&
   -f $verified_source_root/reproducibility/ffmpeg-private/patches/0001-upstream-pr-21668.patch &&
   -f $verified_source_root/reproducibility/ffmpeg-private/patches/0002-dependent-substream-corrections.patch &&
   -f $verified_source_root/reproducibility/ffmpeg-private/patches/0003-private-symbol-version-namespace.patch ]] || {
    printf 'corresponding-source archive is incomplete\n' >&2
    exit 1
}
cmp "$project_root/ffmpeg-private/sources.lock" \
    "$verified_source_root/reproducibility/ffmpeg-private/sources.lock" >/dev/null || {
    printf 'corresponding-source archive contains different source locks\n' >&2
    exit 1
}
cmp "$project_root/ffmpeg-private/configure-flags.sh" \
    "$verified_source_root/reproducibility/ffmpeg-private/configure-flags.sh" \
    >/dev/null || {
    printf 'corresponding-source archive contains different configure flags\n' >&2
    exit 1
}
for patch in "$project_root"/ffmpeg-private/patches/*.patch; do
    cmp "$patch" \
        "$verified_source_root/reproducibility/ffmpeg-private/patches/$(basename "$patch")" \
        >/dev/null || {
        printf 'corresponding-source archive contains a different patch: %s\n' \
            "$(basename "$patch")" >&2
        exit 1
    }
done
if find "$verified_source_root/ffmpeg" -type d \
    \( -name .git -o -name .build \) -print -quit | grep -q .; then
    printf 'corresponding-source archive contains forbidden metadata or build output\n' >&2
    exit 1
fi
git -C "$verified_source_root/ffmpeg" init -q
git -C "$verified_source_root/ffmpeg" add --force --all
verified_source_tree=$(git -C "$verified_source_root/ffmpeg" write-tree)
[[ $verified_source_tree == "$CORRECTED_TREE" ]] || {
    printf 'corresponding-source FFmpeg tree mismatch: %s\n' \
        "$verified_source_tree" >&2
    exit 1
}

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$build_root" && sha256sum --check SHA256SUMS)
else
    while read -r expected file; do
        [[ $(sha256_file "$build_root/$file") == "$expected" ]] || {
            printf 'build checksum mismatch: %s\n' "$file" >&2
            exit 1
        }
    done <"$build_root/SHA256SUMS"
fi

plugin_rel=lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so
plugin="$build_root/$plugin_rel"
[[ -f $plugin ]] || {
    printf 'missing DD+ 7.1 plugin: %s\n' "$plugin" >&2
    exit 1
}
plugin_sha=$(sha256_file "$plugin")
expected_version="0.2.0-${plugin_sha:0:12}-r2"
[[ $version == "$expected_version" ]] || {
    printf 'release version must bind the plugin digest and package revision: %s\n' \
        "$expected_version" >&2
    exit 1
}

provenance="$build_root/BUILD_PROVENANCE.env"
while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[A-Z0-9_]+=[0-9a-f]{64}$ ]] || {
        printf 'locked build provenance contains an unsafe line: %s\n' "$line" >&2
        exit 1
    }
done <"$provenance"
provenance_value() {
    local key=$1 value
    value=$(awk -F= -v key="$key" '$1 == key { count++; value=$2 } END { if (count != 1) exit 1; print value }' \
        "$provenance") || {
        printf 'locked build provenance lacks unique %s\n' "$key" >&2
        exit 1
    }
    printf '%s\n' "$value"
}
while IFS='|' read -r key path; do
    [[ $(provenance_value "$key") == "$(sha256_file "$project_root/$path")" ]] || {
        printf 'locked plugin was built from a different checkout file: %s\n' "$path" >&2
        exit 1
    }
done <<'EOF'
PCM_EAC3_SOURCE_SHA256|plugin/pcm_eac3.c
PCM_EAC3_TEST_HEADER_SHA256|plugin/pcm_eac3_test.h
PCM_EAC3_SELFTEST_SOURCE_SHA256|plugin/pcm_eac3_71_selftest.c
PLUGIN_MAKEFILE_SHA256|plugin/Makefile
BUILD_71_SCRIPT_SHA256|build/build-7.1.sh
FFMPEG_BUILD_SCRIPT_SHA256|ffmpeg-private/build.sh
FFMPEG_CONFIGURE_FLAGS_SHA256|ffmpeg-private/configure-flags.sh
FFMPEG_SOURCE_LOCK_SHA256|ffmpeg-private/sources.lock
EOF

recorded_links="$build_root/PRIVATE_FFMPEG_LINKS"
actual_links="$stage/PRIVATE_FFMPEG_LINKS.actual"
[[ -f $recorded_links && ! -L $recorded_links ]] || {
    printf 'locked build lacks PRIVATE_FFMPEG_LINKS\n' >&2
    exit 1
}
while IFS= read -r -d '' link; do
    relative=${link#"$build_root/"}
    printf '%s -> %s\n' "$relative" "$(readlink "$link")"
done < <(find "$build_root" -type l -print0) | sort >"$actual_links"
cmp "$recorded_links" "$actual_links" >/dev/null || {
    printf 'locked build private-library symlink topology changed\n' >&2
    exit 1
}
[[ $(wc -l <"$actual_links" | tr -d '[:space:]') == 2 ]] || {
    printf 'locked build must contain exactly two private FFmpeg SONAME links\n' >&2
    exit 1
}
grep -Fxq \
    'lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62 -> libavcodec-steamos-eac3-7_1.so.62.30.100' \
    "$actual_links" || {
    printf 'locked build has an unexpected private libavcodec link\n' >&2
    exit 1
}
grep -Fxq \
    'lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so.60 -> libavutil-steamos-eac3-7_1.so.60.30.100' \
    "$actual_links" || {
    printf 'locked build has an unexpected private libavutil link\n' >&2
    exit 1
}
private_runtime_listing="$stage/private-runtime.list"
while IFS= read -r -d '' runtime_file; do
    printf '%s\n' "${runtime_file##*/}"
done < <(
    find "$build_root/lib/private-ffmpeg" -mindepth 1 -maxdepth 1 \
        \( -type f -o -type l \) -print0
) | sort >"$private_runtime_listing"
cat >"$stage/private-runtime.expected" <<'EOF'
libavcodec-steamos-eac3-7_1.so.62
libavcodec-steamos-eac3-7_1.so.62.30.100
libavutil-steamos-eac3-7_1.so.60
libavutil-steamos-eac3-7_1.so.60.30.100
EOF
cmp "$stage/private-runtime.expected" "$private_runtime_listing" >/dev/null || {
    printf 'locked build private FFmpeg closure is not the exact two-library allowlist\n' >&2
    exit 1
}
package_name="steamos-eac3-71-$version"
package_root="$stage/$package_name"
archive="$artifact_dir/$package_name.tar.gz"
archive_temp="$artifact_dir/.$package_name.tar.gz.tmp"

[[ ! -e $archive && ! -L $archive &&
   ! -e $archive.sha256 && ! -L $archive.sha256 ]] || {
    printf 'refusing to overwrite an existing release artifact: %s\n' "$archive" >&2
    exit 1
}
[[ ! -e $archive_temp && ! -L $archive_temp ]] || {
    printf 'remove the stale package temp only after inspecting it: %s\n' \
        "$archive_temp" >&2
    exit 1
}

mkdir -p \
    "$package_root/bin" \
    "$package_root/lib/alsa-lib" \
    "$package_root/lib/private-ffmpeg" \
    "$package_root/licenses" \
    "$package_root/source/ffmpeg-private/patches" \
    "$package_root/source/ffmpeg-private/tests" \
    "$package_root/source/plugin" \
    "$artifact_dir"
install -m 0755 \
    "$build_root/bin/pcm-eac3-71-selftest" \
    "$package_root/bin/pcm-eac3-71-selftest"
install -m 0755 "$plugin" "$package_root/$plugin_rel"
for private_library in \
    libavcodec-steamos-eac3-7_1.so.62.30.100 \
    libavutil-steamos-eac3-7_1.so.60.30.100; do
    install -m 0755 \
        "$build_root/lib/private-ffmpeg/$private_library" \
        "$package_root/lib/private-ffmpeg/$private_library"
done
ln -s libavcodec-steamos-eac3-7_1.so.62.30.100 \
    "$package_root/lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62"
ln -s libavutil-steamos-eac3-7_1.so.60.30.100 \
    "$package_root/lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so.60"
install -m 0644 \
    "$build_root/PRIVATE_FFMPEG_LINKS" \
    "$build_root/BUILD_PROVENANCE.env" \
    "$build_root/FFMPEG_BUILD_CONFIGURATION.txt" \
    "$project_root/README.md" \
    "$project_root/COPYING.LGPL-2.1" \
    "$project_root/sources.lock" \
    "$package_root/"
install -m 0644 "$repository_root/LICENSE" "$package_root/LICENSE-MIT"
install -m 0644 \
    "$repository_root/THIRD_PARTY_NOTICES.md" \
    "$package_root/THIRD_PARTY_NOTICES.md"
install -m 0644 \
    "$verified_source_root/ffmpeg/LICENSE.md" \
    "$package_root/licenses/FFMPEG-LICENSE.md"
install -m 0644 \
    "$verified_source_root/ffmpeg/COPYING.LGPLv2.1" \
    "$package_root/licenses/COPYING.LGPLv2.1"
install -m 0644 \
    "$verified_source_root/FFMPEG_CHANGES.diff" \
    "$package_root/FFMPEG_CHANGES.diff"
install -m 0644 \
    "$source_archive.sha256" \
    "$package_root/CORRESPONDING_SOURCE.sha256"
cp -R "$project_root/deploy" "$package_root/deploy"

install -m 0644 \
    "$project_root/plugin/Makefile" \
    "$project_root/plugin/pcm_eac3.c" \
    "$project_root/plugin/pcm_eac3_test.h" \
    "$project_root/plugin/pcm_eac3_71_selftest.c" \
    "$package_root/source/plugin/"
install -m 0644 \
    "$project_root/ffmpeg-private/README.md" \
    "$project_root/ffmpeg-private/sources.lock" \
    "$project_root/ffmpeg-private/prepare-source.sh" \
    "$project_root/ffmpeg-private/build.sh" \
    "$project_root/ffmpeg-private/configure-flags.sh" \
    "$project_root/ffmpeg-private/audit-elf.sh" \
    "$package_root/source/ffmpeg-private/"
install -m 0644 "$project_root"/ffmpeg-private/patches/*.patch \
    "$package_root/source/ffmpeg-private/patches/"
install -m 0644 \
    "$project_root/ffmpeg-private/tests/run.sh" \
    "$project_root/ffmpeg-private/tests/test_encoder.py" \
    "$project_root/ffmpeg-private/tests/test_patch_contract.py" \
    "$package_root/source/ffmpeg-private/tests/"

cat >"$package_root/FFMPEG-NOTICE.md" <<EOF
# Modified FFmpeg runtime notice

This private release dynamically links the ALSA plugin and its self-test to a
modified FFmpeg build covered by the GNU Lesser General Public License,
version 2.1 or later. The runtime closure contains only:

- libavcodec${BUILD_SUFFIX}.so.62
- libavutil${BUILD_SUFFIX}.so.60

The build is based on FFmpeg commit ${FFMPEG_PARENT_COMMIT} and corrected tree
${CORRECTED_TREE}. Its complete corresponding source is published beside this
archive as ${source_name} with SHA-256 ${recorded_source_sha}. Exact FFmpeg
license text, changes, configuration, source locks, patches, and build scripts
are included in this archive. No Dolby or Valve certification or endorsement
is claimed.
EOF

cat >"$package_root/FFMPEG-CHANGES.md" <<EOF
# FFmpeg change record

- Base commit: ${FFMPEG_PARENT_COMMIT}
- Base tree: ${FFMPEG_PARENT_TREE}
- Dependent-substream PR head: ${DEPENDENT_PR_HEAD}
- Upstream patch SHA-256: ${DEPENDENT_PR_PATCH_SHA256}
- Dependent-substream tree: ${DEPENDENT_PR_TREE}
- Local correction patch SHA-256: ${CORRECTION_PATCH_SHA256}
- Encoder-correction tree: ${CORRECTION_TREE}
- Symbol-isolation patch SHA-256: ${ISOLATION_PATCH_SHA256}
- Final corrected tree: ${CORRECTED_TREE}
- Local change date: 2026-08-01

FFMPEG_CHANGES.diff is the complete binary-capable diff from the pinned base
commit to the final corrected tree. The private build uses distinct SONAME and
ELF symbol-version namespaces. Packaging revision r2 prunes unreachable FFmpeg
DSOs and retains only libavcodec and libavutil.
EOF

cat >"$package_root/manifest.env" <<EOF
RELEASE_VERSION=$version
CORRECTED_FFMPEG_TREE=$CORRECTED_TREE
FFMPEG_PARENT_COMMIT=$FFMPEG_PARENT_COMMIT
FFMPEG_PARENT_TREE=$FFMPEG_PARENT_TREE
DEPENDENT_PR_HEAD=$DEPENDENT_PR_HEAD
DEPENDENT_PR_PATCH_SHA256=$DEPENDENT_PR_PATCH_SHA256
DEPENDENT_PR_TREE=$DEPENDENT_PR_TREE
CORRECTION_PATCH_SHA256=$CORRECTION_PATCH_SHA256
CORRECTION_TREE=$CORRECTION_TREE
ISOLATION_PATCH_SHA256=$ISOLATION_PATCH_SHA256
SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH
CORRESPONDING_SOURCE_ARCHIVE=$source_name
CORRESPONDING_SOURCE_SHA256=$recorded_source_sha
BUILD_SUFFIX=$BUILD_SUFFIX
PLUGIN_RELATIVE_PATH=$plugin_rel
PLUGIN_SHA256=$plugin_sha
PROFILE_ID=output:hdmi-eac3-surround71
PROFILE_LABEL=Digital_Surround_7.1_HDMI_eARC_Dolby_Digital_Plus
INDEPENDENT_BITRATE_KBPS=768
DEPENDENT_BITRATE_KBPS=512
DEPENDENT_CHANMAP=0x1A00
EOF

(
    cd "$package_root"
    find . -type f ! -name SHA256SUMS ! -name .SHA256SUMS.tmp -print0 |
        sort -z | xargs -0 sha256sum >.SHA256SUMS.tmp
    mv .SHA256SUMS.tmp SHA256SUMS
    sha256sum --check SHA256SUMS >/dev/null
)

python3 - "$stage" "$package_name" "$archive_temp" "$SOURCE_DATE_EPOCH" <<'PY'
import gzip
import os
import sys
import tarfile

stage, package_name, output, epoch_text = sys.argv[1:]
epoch = int(epoch_text)
root = os.path.join(stage, package_name)
paths = [root]
for current, directories, files in os.walk(root, followlinks=False):
    directories.sort()
    files.sort()
    paths.extend(os.path.join(current, name) for name in directories)
    paths.extend(os.path.join(current, name) for name in files)

with open(output, "wb") as raw:
    with gzip.GzipFile(filename="", mode="wb", fileobj=raw,
                       compresslevel=9, mtime=epoch) as compressed:
        with tarfile.open(fileobj=compressed, mode="w",
                          format=tarfile.PAX_FORMAT, dereference=False) as archive:
            for path in paths:
                name = os.path.relpath(path, stage)
                info = archive.gettarinfo(path, arcname=name)
                info.uid = 0
                info.gid = 0
                info.uname = "root"
                info.gname = "root"
                info.mtime = epoch
                info.pax_headers = {}
                if info.isdir():
                    info.mode = 0o755
                elif info.issym():
                    info.mode = 0o777
                elif info.isreg():
                    info.mode = 0o755 if info.mode & 0o111 else 0o644
                else:
                    raise SystemExit(f"unsupported binary archive member: {name!r}")
                if info.isreg():
                    with open(path, "rb") as contents:
                        archive.addfile(info, contents)
                else:
                    archive.addfile(info)
PY

verify_root="$stage/verify"
mkdir "$verify_root"
tar -xzf "$archive_temp" -C "$verify_root"
cmp "$package_root/manifest.env" \
    "$verify_root/$package_name/manifest.env" >/dev/null
cmp "$package_root/SHA256SUMS" \
    "$verify_root/$package_name/SHA256SUMS" >/dev/null
(cd "$verify_root/$package_name" && sha256sum --check SHA256SUMS >/dev/null)
[[ $(sha256_file "$verify_root/$package_name/$plugin_rel") == "$plugin_sha" ]] || {
    printf 'binary archive plugin readback mismatch\n' >&2
    exit 1
}
verify_links="$stage/verify-links"
(
    cd "$verify_root/$package_name"
    while IFS= read -r -d '' link; do
        printf '%s -> %s\n' "${link#./}" "$(readlink "$link")"
    done < <(find . -type l -print0) | sort
) >"$verify_links"
cmp "$package_root/PRIVATE_FFMPEG_LINKS" "$verify_links" >/dev/null || {
    printf 'binary archive symlink readback mismatch\n' >&2
    exit 1
}
mv "$archive_temp" "$archive"
checksum=$(sha256_file "$archive")
printf '%s  %s\n' "$checksum" "$(basename "$archive")" >"$archive.sha256"

printf '%s\n%s\n' "$archive" "$archive.sha256"
