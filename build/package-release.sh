#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
PROJECT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
REPOSITORY_DIR="$PROJECT_DIR"
BUILD_DIR="$PROJECT_DIR/.build"
ARTIFACT_DIR="$REPOSITORY_DIR/artifacts"
version=${1:-}
stage=

usage() {
    printf '%s\n' 'usage: package-release.sh VERSION'
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

cleanup() {
    if [[ -n ${stage:-} &&
          $stage == "${TMPDIR:-/tmp}/steamos-eac3-package."* ]]; then
        rm -rf "$stage"
    fi
}
trap cleanup EXIT

[[ -n $version ]] || {
    usage >&2
    exit 2
}
[[ $version =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] || {
    printf 'invalid release version: %s\n' "$version" >&2
    exit 2
}

for required in \
    "$BUILD_DIR/libasound_module_pcm_steamos_eac3.so" \
    "$BUILD_DIR/alsa-longmax-harness" \
    "$BUILD_DIR/SHA256SUMS"; do
    [[ -f $required ]] || {
        printf 'missing pinned build output: %s\n' "$required" >&2
        exit 1
    }
done

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$BUILD_DIR" && sha256sum --check SHA256SUMS)
else
    while read -r expected file; do
        [[ $(sha256_file "$BUILD_DIR/$file") == "$expected" ]] || {
            printf 'checksum mismatch: %s\n' "$file" >&2
            exit 1
        }
    done <"$BUILD_DIR/SHA256SUMS"
fi

stage=$(mktemp -d "${TMPDIR:-/tmp}/steamos-eac3-package.XXXXXX")
package_name="steamos-eac3-$version"
package_root="$stage/$package_name"
archive="$ARTIFACT_DIR/$package_name.tar.gz"
archive_temp="$ARTIFACT_DIR/.$package_name.tar.gz.tmp"

mkdir -p "$package_root" "$ARTIFACT_DIR"
install -m 0644 \
    "$BUILD_DIR/libasound_module_pcm_steamos_eac3.so" \
    "$package_root/libasound_module_pcm_steamos_eac3.so"
install -m 0755 \
    "$BUILD_DIR/alsa-longmax-harness" \
    "$package_root/alsa-longmax-harness"
install -m 0644 \
    "$BUILD_DIR/SHA256SUMS" \
    "$PROJECT_DIR/README.md" \
    "$PROJECT_DIR/COPYING.LGPL-2.1" \
    "$PROJECT_DIR/sources.lock" \
    "$package_root/"
install -m 0644 \
    "$REPOSITORY_DIR/LICENSE" \
    "$package_root/LICENSE-MIT"
install -m 0644 \
    "$REPOSITORY_DIR/THIRD_PARTY_NOTICES.md" \
    "$package_root/THIRD_PARTY_NOTICES.md"
cp -R "$PROJECT_DIR/deploy" "$package_root/deploy"

COPYFILE_DISABLE=1 tar -C "$stage" -czf "$archive_temp" "$package_name"
mv "$archive_temp" "$archive"
checksum=$(sha256_file "$archive")
printf '%s  %s\n' "$checksum" "$(basename "$archive")" \
    >"$archive.sha256"

printf '%s\n' "$archive" "$archive.sha256"
