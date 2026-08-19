#!/usr/bin/env bash
set -euo pipefail

PREFIX=${1:?usage: audit-elf.sh PREFIX}
SUFFIX=-steamos-eac3-7_1

for tool in find ldd readelf realpath; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "missing required ELF audit tool: $tool" >&2
        exit 1
    }
done
PREFIX_REAL=$(realpath "$PREFIX")

expected_version_node() {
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

codec=$(find "$PREFIX/lib" -maxdepth 1 -type f -name "libavcodec${SUFFIX}.so.*" | head -1)
[[ -n "$codec" ]] || { echo "private libavcodec not found" >&2; exit 1; }

while IFS= read -r elf; do
    dynamic=$(readelf -dW "$elf")
    while IFS= read -r needed; do
        case "$needed" in
            libav*.so*|libsw*.so*)
                [[ "$needed" == *"$SUFFIX"* ]] || {
                    echo "$elf needs unsuffixed FFmpeg library $needed" >&2
                    exit 1
                }
                ;;
        esac
    done < <(sed -n 's/.*Shared library: \[\([^]]*\)\].*/\1/p' <<<"$dynamic")

    runpath=$(sed -n 's/.*\(RUNPATH\|RPATH\).*\[\([^]]*\)\].*/\2/p' <<<"$dynamic")
    [[ "$runpath" == *'$ORIGIN'* ]] || {
        echo "$elf lacks an origin-relative RUNPATH" >&2
        exit 1
    }
    IFS=: read -r -a entries <<<"$runpath"
    for entry in "${entries[@]}"; do
        [[ "$entry" == '$ORIGIN' || "$entry" == '$ORIGIN/../lib' ]] || {
            echo "$elf has disallowed RUNPATH entry: $entry" >&2
            exit 1
        }
    done

    if expected_node=$(expected_version_node "$elf"); then
        version_info=$(readelf --version-info "$elf")
        grep -Fq "Name: $expected_node" <<<"$version_info" || {
            echo "$elf lacks its private symbol-version namespace $expected_node" >&2
            exit 1
        }
        if grep -Eq 'Name: (LIBAVCODEC_62|LIBAVDEVICE_62|LIBAVFILTER_11|LIBAVFORMAT_62|LIBAVUTIL_60|LIBSWRESAMPLE_6|LIBSWSCALE_9)([[:space:]]|$)' \
            <<<"$version_info"; then
            echo "$elf still defines a stock FFmpeg symbol-version namespace" >&2
            exit 1
        fi
    fi
done < <(find "$PREFIX/bin" "$PREFIX/lib" -type f -exec sh -c 'file -b "$1" | grep -q ELF' _ {} \; -print)

version_info=$(readelf --version-info "$codec")
grep -Fq 'LIBAVCODEC_STEAMOS_EAC3_7_1_62' <<<"$version_info" || {
    echo "private libavcodec lacks its isolated versioned symbols" >&2
    exit 1
}

ldd_output=$(env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT \
    ldd "$PREFIX/bin/ffmpeg")
if grep -q 'not found' <<<"$ldd_output"; then
    echo "$ldd_output" >&2
    exit 1
fi
while IFS= read -r resolved; do
    resolved_real=$(realpath "$resolved")
    [[ "$resolved_real" == "$PREFIX_REAL/lib/"* ]] || {
        echo "private FFmpeg dependency resolved outside prefix: $resolved" >&2
        exit 1
    }
done < <(awk '/lib(av|sw).*steamos-eac3-7_1.*=>/ { print $3 }' <<<"$ldd_output")

echo "ELF isolation audit: PASS"
