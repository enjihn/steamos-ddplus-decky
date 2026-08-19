#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091
source "$ROOT/sources.lock"
# shellcheck disable=SC1091
source "$ROOT/configure-flags.sh"

if [[ $(uname -s) != Linux ]]; then
    echo "this production build targets Linux/SteamOS; refusing host $(uname -s)" >&2
    exit 1
fi

for tool in file patchelf readelf; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "missing production build dependency: $tool" >&2
        exit 1
    }
done
if [[ $(uname -m) == x86_64 ]]; then
    command -v nasm >/dev/null 2>&1 || {
        echo "missing production x86 assembly dependency: nasm" >&2
        exit 1
    }
fi

SOURCE_DIR="$ROOT/.build/source/$CORRECTED_TREE"
BUILD_DIR="$ROOT/.build/build/$CORRECTED_TREE"
PREFIX=${FFMPEG_PRIVATE_PREFIX:-"$ROOT/.build/prefix/$CORRECTED_TREE"}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '1')}

"$ROOT/prepare-source.sh" "$SOURCE_DIR" >/dev/null
for fresh_path in "$BUILD_DIR" "$PREFIX"; do
    [[ ! -e $fresh_path && ! -L $fresh_path ]] || {
        echo "refusing to reuse private FFmpeg build path: $fresh_path" >&2
        exit 1
    }
done
mkdir -p "$BUILD_DIR" "$PREFIX"

cd "$BUILD_DIR"
"$SOURCE_DIR/configure" \
    --prefix="$PREFIX" \
    --libdir="$PREFIX/lib" \
    --shlibdir="$PREFIX/lib" \
    --build-suffix="$BUILD_SUFFIX" \
    "${FFMPEG_PRIVATE_CONFIGURE_FLAGS[@]}"

make -j"$JOBS"
make install

while IFS= read -r elf; do
    patchelf --set-rpath '$ORIGIN:$ORIGIN/../lib' "$elf"
done < <(find "$PREFIX/bin" "$PREFIX/lib" -type f \
    -exec sh -c 'file -b "$1" | grep -q ELF' _ {} \; -print)

"$ROOT/audit-elf.sh" "$PREFIX"
"$ROOT/tests/run.sh" "$PREFIX"

printf 'FFMPEG_PRIVATE_PREFIX=%s\n' "$PREFIX"
printf 'PKG_CONFIG_PATH=%s/lib/pkgconfig\n' "$PREFIX"
