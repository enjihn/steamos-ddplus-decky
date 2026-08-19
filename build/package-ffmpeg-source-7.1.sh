#!/usr/bin/env bash
set -euo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
project_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
repository_root=$project_root
private_root="$project_root/ffmpeg-private"
# shellcheck source=../ffmpeg-private/sources.lock
source "$private_root/sources.lock"

artifact_dir=${ARTIFACT_DIR:-"$repository_root/artifacts"}
source_dir=${FFMPEG_SOURCE_CACHE:-"$private_root/.build/source/$CORRECTED_TREE"}
package_name="ffmpeg-steamos-eac3-7_1-source-$CORRECTED_TREE-$SOURCE_BUNDLE_REVISION"
archive="$artifact_dir/$package_name.tar.gz"
checksum_file="$archive.sha256"
stage=
verify_dir=
archive_temp=
checksum_temp=
tool_dir=
published_archive=0

cleanup() {
    if [[ -n ${archive_temp:-} && -f $archive_temp ]]; then
        rm -f -- "$archive_temp"
    fi
    if [[ -n ${checksum_temp:-} && -f $checksum_temp ]]; then
        rm -f -- "$checksum_temp"
    fi
    if [[ $published_archive == 1 && -f $archive ]]; then
        rm -f -- "$archive"
    fi
    for temporary_dir in "${stage:-}" "${verify_dir:-}" "${tool_dir:-}"; do
        if [[ -n $temporary_dir && -d $temporary_dir ]]; then
            find "$temporary_dir" -depth -delete
        fi
    done
}
trap cleanup EXIT HUP INT TERM

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        printf 'missing SHA-256 tool (sha256sum or shasum)\n' >&2
        return 1
    fi
}

for tool in git python3 tar; do
    command -v "$tool" >/dev/null 2>&1 || {
        printf 'missing required tool: %s\n' "$tool" >&2
        exit 1
    }
done

# prepare-source.sh intentionally uses sha256sum. Supply a private compatibility
# shim on macOS rather than changing its locked verification behavior.
if ! command -v sha256sum >/dev/null 2>&1; then
    command -v shasum >/dev/null 2>&1 || {
        printf 'missing SHA-256 tool (sha256sum or shasum)\n' >&2
        exit 1
    }
    tool_dir=$(mktemp -d "${TMPDIR:-/tmp}/ffmpeg-source-tools.XXXXXX")
    printf '%s\n' \
        '#!/bin/sh' \
        'exec shasum -a 256 "$@"' >"$tool_dir/sha256sum"
    chmod 0755 "$tool_dir/sha256sum"
    PATH="$tool_dir:$PATH"
    export PATH
fi

mkdir -p -- "$artifact_dir"
[[ ! -e $archive && ! -L $archive &&
   ! -e $checksum_file && ! -L $checksum_file ]] || {
    printf 'refusing to overwrite source artifact: %s\n' "$archive" >&2
    exit 1
}

# This validates both vendored patch hashes and the exact staged corrected tree.
prepared_source=$("$private_root/prepare-source.sh" "$source_dir")
[[ $prepared_source == "$source_dir" ]] || {
    printf 'prepare-source returned an unexpected path: %s\n' "$prepared_source" >&2
    exit 1
}
[[ $(git -C "$source_dir" write-tree) == "$CORRECTED_TREE" ]] || {
    printf 'prepared source tree changed after verification\n' >&2
    exit 1
}

stage=$(mktemp -d "${TMPDIR:-/tmp}/ffmpeg-source-package.XXXXXX")
package_root="$stage/$package_name"
mkdir -p \
    "$package_root/ffmpeg" \
    "$package_root/reproducibility/ffmpeg-private/patches" \
    "$package_root/reproducibility/ffmpeg-private/tests" \
    "$package_root/licenses"

# Export the corrected Git index, not the checkout. Unlike git archive,
# checkout-index does not honor export-ignore attributes, so the result is the
# complete locked tree while still excluding .git, caches, and build output.
git -C "$source_dir" checkout-index --all --prefix="$package_root/ffmpeg/"

install -m 0644 \
    "$private_root/sources.lock" \
    "$private_root/README.md" \
    "$private_root/build.sh" \
    "$private_root/configure-flags.sh" \
    "$private_root/audit-elf.sh" \
    "$private_root/prepare-source.sh" \
    "$package_root/reproducibility/ffmpeg-private/"
install -m 0644 "$private_root"/patches/*.patch \
    "$package_root/reproducibility/ffmpeg-private/patches/"
install -m 0644 \
    "$private_root/tests/run.sh" \
    "$private_root/tests/test_encoder.py" \
    "$private_root/tests/test_patch_contract.py" \
    "$package_root/reproducibility/ffmpeg-private/tests/"
install -m 0644 \
    "$source_dir/COPYING.LGPLv2.1" \
    "$source_dir/LICENSE.md" \
    "$project_root/COPYING.LGPL-2.1" \
    "$repository_root/THIRD_PARTY_NOTICES.md" \
    "$package_root/licenses/"

git -C "$source_dir" diff --cached --binary "$FFMPEG_PARENT_COMMIT" -- \
    >"$package_root/FFMPEG_CHANGES.diff"
[[ -s $package_root/FFMPEG_CHANGES.diff ]] || {
    printf 'generated FFmpeg changes diff is empty\n' >&2
    exit 1
}

# Record the exact production flags without embedding a machine-specific
# prefix. build.sh supplies prefix, libdir, shlibdir, and build suffix.
# shellcheck disable=SC1091
source "$private_root/configure-flags.sh"
{
    printf '%s\n' \
        'FFmpeg production configure arguments' \
        "--build-suffix=$BUILD_SUFFIX" \
        '--prefix=<release-build-prefix>' \
        '--libdir=<release-build-prefix>/lib' \
        '--shlibdir=<release-build-prefix>/lib'
    printf '%s\n' "${FFMPEG_PRIVATE_CONFIGURE_FLAGS[@]}"
} >"$package_root/FFMPEG_BUILD_CONFIGURATION.txt"

cat >"$package_root/SOURCE_BUNDLE.txt" <<EOF
SteamOS DD+ 7.1 private FFmpeg corresponding source

Corrected Git tree: $CORRECTED_TREE
FFmpeg parent commit: $FFMPEG_PARENT_COMMIT
FFmpeg parent tree: $FFMPEG_PARENT_TREE
Source date epoch: $SOURCE_DATE_EPOCH
Dependent-substream PR head: $DEPENDENT_PR_HEAD
Dependent-substream PR tree: $DEPENDENT_PR_TREE
Upstream patch SHA-256: $DEPENDENT_PR_PATCH_SHA256
Correction patch SHA-256: $CORRECTION_PATCH_SHA256
Encoder-correction Git tree: $CORRECTION_TREE
Symbol-isolation patch SHA-256: $ISOLATION_PATCH_SHA256
Build suffix: $BUILD_SUFFIX
Source bundle revision: $SOURCE_BUNDLE_REVISION

ffmpeg/ is the complete corrected FFmpeg Git tree named above. It was exported
from that tree object and contains no Git metadata or build output.
reproducibility/ contains the immutable locks, exact patches, preparation and
build scripts used for the accompanying private shared-library build.
licenses/ contains FFmpeg's license overview, LGPL text, and project notices.
FFMPEG_CHANGES.diff is the complete binary-capable diff from the pinned parent
to the corrected tree. FFMPEG_BUILD_CONFIGURATION.txt records the exact
production configure arguments without a machine-specific build prefix.
EOF

if find "$package_root" -type d \( -name .git -o -name .build \) -print -quit |
    grep -q .; then
    printf 'refusing source bundle containing Git metadata or build output\n' >&2
    exit 1
fi

source_date_epoch=${FFMPEG_SOURCE_DATE_EPOCH_OVERRIDE:-$SOURCE_DATE_EPOCH}
[[ $source_date_epoch =~ ^[0-9]+$ &&
   $source_date_epoch == "$SOURCE_DATE_EPOCH" ]] || {
    printf 'invalid or unlocked source date epoch: %s\n' "$source_date_epoch" >&2
    exit 1
}

archive_temp=$(mktemp "$artifact_dir/.$package_name.tar.gz.XXXXXX")
python3 - "$stage" "$package_name" "$archive_temp" "$source_date_epoch" <<'PY'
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
                    raise SystemExit(f"unsupported source archive member: {name!r}")
                if info.isreg():
                    with open(path, "rb") as contents:
                        archive.addfile(info, contents)
                else:
                    archive.addfile(info)
PY

verify_dir=$(mktemp -d "${TMPDIR:-/tmp}/ffmpeg-source-verify.XXXXXX")
tar -xzf "$archive_temp" -C "$verify_dir"
verified_root="$verify_dir/$package_name"
[[ -f $verified_root/ffmpeg/LICENSE.md &&
   -f $verified_root/ffmpeg/COPYING.LGPLv2.1 &&
   -s $verified_root/FFMPEG_CHANGES.diff &&
   -f $verified_root/FFMPEG_BUILD_CONFIGURATION.txt &&
   -f $verified_root/reproducibility/ffmpeg-private/sources.lock &&
   -f $verified_root/reproducibility/ffmpeg-private/configure-flags.sh &&
   -f $verified_root/reproducibility/ffmpeg-private/patches/0001-upstream-pr-21668.patch &&
   -f $verified_root/reproducibility/ffmpeg-private/patches/0002-dependent-substream-corrections.patch &&
   -f $verified_root/reproducibility/ffmpeg-private/patches/0003-private-symbol-version-namespace.patch &&
   -f $verified_root/licenses/THIRD_PARTY_NOTICES.md ]] || {
    printf 'source archive is incomplete\n' >&2
    exit 1
}
if find "$verified_root" -type d \( -name .git -o -name .build \) -print -quit |
    grep -q .; then
    printf 'source archive contains forbidden Git metadata or build output\n' >&2
    exit 1
fi

# Reconstruct a Git index from the extracted FFmpeg subtree and prove that the
# archive still represents the exact locked corrected tree, including modes.
git -C "$verified_root/ffmpeg" init -q
# A newly initialized index would otherwise omit two upstream files matched by
# FFmpeg's own .gitignore even though they are tracked in the locked source.
git -C "$verified_root/ffmpeg" add --force --all
verified_tree=$(git -C "$verified_root/ffmpeg" write-tree)
[[ $verified_tree == "$CORRECTED_TREE" ]] || {
    printf 'archived FFmpeg tree mismatch: %s\n' "$verified_tree" >&2
    exit 1
}

chmod 0644 "$archive_temp"
mv -- "$archive_temp" "$archive"
archive_temp=
published_archive=1
checksum=$(sha256_file "$archive")
checksum_temp=$(mktemp "$artifact_dir/.$package_name.sha256.XXXXXX")
printf '%s  %s\n' "$checksum" "$(basename -- "$archive")" >"$checksum_temp"
chmod 0644 "$checksum_temp"
mv -- "$checksum_temp" "$checksum_file"
checksum_temp=
published_archive=0

printf '%s\n%s\n' "$archive" "$checksum_file"
