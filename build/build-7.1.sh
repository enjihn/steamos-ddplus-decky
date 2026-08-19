#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=../ffmpeg-private/sources.lock
source "${project_root}/ffmpeg-private/sources.lock"

private_root="${project_root}/ffmpeg-private"
private_prefix="${private_root}/.build/prefix/${CORRECTED_TREE}"
output_parent="${project_root}/.build/eac3-71"
output_dir="${output_parent}/${CORRECTED_TREE}"
plugin_name=libasound_module_pcm_steamos_eac3_71.so
private_packages="alsa libavcodec${BUILD_SUFFIX} libavutil${BUILD_SUFFIX}"
stage=

cleanup() {
    if [[ -n ${stage:-} &&
          $stage == "${project_root}/.build/eac3-71-stage."* &&
          -d $stage ]]; then
        find "$stage" -depth -delete
    fi
}
trap cleanup EXIT

[[ $(uname -s) == Linux ]] || {
    printf 'DD+ 7.1 production artifacts must be built on Linux\n' >&2
    exit 1
}
[[ ! -e $output_dir ]] || {
    printf 'refusing to overwrite an existing locked output: %s\n' "$output_dir" >&2
    exit 1
}

"${private_root}/build.sh"

private_pc="${private_prefix}/lib/pkgconfig"
PKG_CONFIG_PATH="$private_pc" pkg-config --exists $private_packages

# build-in-lima copies the source tree with preserved mtimes.  Remove only the
# uniquely named 7.1 target first so a stale local artifact can never satisfy
# Make while the source-level self-test compiles newer code.
make -C "${project_root}/plugin" \
    TARGET="$plugin_name" \
    clean
make -C "${project_root}/plugin" \
    TARGET="$plugin_name" \
    PACKAGES="$private_packages" \
    PKG_CONFIG_PATH="$private_pc" \
    PRIVATE_RUNPATH='$$ORIGIN/../private-ffmpeg' \
    all

mkdir -p "$output_parent"
stage=$(mktemp -d "${project_root}/.build/eac3-71-stage.XXXXXX")
install -d -m 0755 \
    "$stage/bin" \
    "$stage/lib/alsa-lib" \
    "$stage/lib/private-ffmpeg"
install -m 0755 \
    "${project_root}/plugin/${plugin_name}" \
    "$stage/lib/alsa-lib/${plugin_name}"

private_lib_count=0
while IFS= read -r -d '' library; do
    cp -a "$library" "$stage/lib/private-ffmpeg/"
    private_lib_count=$((private_lib_count + 1))
done < <(
    find "${private_prefix}/lib" -maxdepth 1 \
        \( -type f -o -type l \) \
        \( -name "libavcodec${BUILD_SUFFIX}.so.[0-9]*" -o \
           -name "libavutil${BUILD_SUFFIX}.so.[0-9]*" \) \
        -print0
)
[[ $private_lib_count -eq 4 ]] || {
    printf 'private FFmpeg runtime closure must contain two DSOs and two SONAME links; got %s\n' \
        "$private_lib_count" >&2
    exit 1
}

read -r -a private_cflags <<<"$(
    PKG_CONFIG_PATH="$private_pc" pkg-config --cflags $private_packages
)"
read -r -a private_libs <<<"$(
    PKG_CONFIG_PATH="$private_pc" pkg-config --libs $private_packages
)"
"${CC:-cc}" -std=gnu11 -O2 -g \
    -DPIC -fPIC -Wall -Wextra -Werror \
    -Wno-error=deprecated-declarations \
    "${private_cflags[@]}" \
    "${project_root}/plugin/pcm_eac3_71_selftest.c" \
    "${project_root}/plugin/pcm_eac3.c" \
    "${private_libs[@]}" \
    -Wl,--enable-new-dtags \
    -Wl,-rpath,'$ORIGIN/../lib/private-ffmpeg' \
    -o "$stage/bin/pcm-eac3-71-selftest"

plugin="$stage/lib/alsa-lib/${plugin_name}"
dynamic=$(readelf -dW "$plugin")
grep -F "Shared library: [libavcodec${BUILD_SUFFIX}.so." <<<"$dynamic" >/dev/null
grep -F "Shared library: [libavutil${BUILD_SUFFIX}.so." <<<"$dynamic" >/dev/null
if grep -E 'Shared library: \[lib(av|sw)[^]]*\.so' <<<"$dynamic" |
   grep -Fv -- "$BUILD_SUFFIX" >/dev/null; then
    printf '7.1 plugin contains an unsuffixed FFmpeg dependency\n' >&2
    exit 1
fi
runpath=$(sed -n 's/.*RUNPATH.*\[\([^]]*\)\].*/\1/p' <<<"$dynamic")
[[ $runpath == '$ORIGIN/../private-ffmpeg' ]] || {
    printf 'unexpected 7.1 plugin RUNPATH: %s\n' "$runpath" >&2
    exit 1
}
readelf -Ws "$plugin" | grep -F '_snd_pcm_steamos_eac3_7_1_open' >/dev/null
for consumer in "$plugin" "$stage/bin/pcm-eac3-71-selftest"; do
    version_info=$(readelf --version-info "$consumer")
    grep -Fq 'LIBAVCODEC_STEAMOS_EAC3_7_1_62' <<<"$version_info" || {
        printf '%s lacks the private libavcodec symbol-version requirement\n' "$consumer" >&2
        exit 1
    }
    grep -Fq 'LIBAVUTIL_STEAMOS_EAC3_7_1_60' <<<"$version_info" || {
        printf '%s lacks the private libavutil symbol-version requirement\n' "$consumer" >&2
        exit 1
    }
    if grep -Eq 'Name: (LIBAVCODEC_(61|62)|LIBAVUTIL_(59|60))([[:space:]]|$)' \
        <<<"$version_info"; then
        printf '%s still requires a stock FFmpeg symbol-version namespace\n' "$consumer" >&2
        exit 1
    fi
done

ldd_output=$(env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT ldd "$plugin")
if grep -F 'not found' <<<"$ldd_output" >/dev/null; then
    printf '%s\n' "$ldd_output" >&2
    exit 1
fi
while IFS= read -r resolved; do
    canonical=$(readlink -f -- "$resolved") || {
        printf 'could not canonicalize private FFmpeg dependency: %s\n' \
            "$resolved" >&2
        exit 1
    }
    [[ $canonical == "$stage/lib/private-ffmpeg/"* ]] || {
        printf 'private FFmpeg dependency escaped the release tree: %s\n' \
            "$canonical" >&2
        exit 1
    }
done < <(
    awk '/lib(av|sw).*steamos-eac3-7_1.*=>/ { print $3 }' \
        <<<"$ldd_output"
)

env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT python3 \
    "${project_root}/tests/test_71_loader_coexistence.py" \
    --plugin "$plugin" \
    --private-lib-dir "$stage/lib/private-ffmpeg"

env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT \
    "$stage/bin/pcm-eac3-71-selftest"

"${private_prefix}/bin/ffmpeg" -buildconf \
    >"$stage/FFMPEG_BUILD_CONFIGURATION.txt"
for required_flag in \
    --disable-autodetect \
    --disable-gpl \
    --disable-nonfree \
    --disable-version3 \
    --disable-static \
    --enable-shared; do
    grep -F -- "$required_flag" "$stage/FFMPEG_BUILD_CONFIGURATION.txt" \
        >/dev/null || {
        printf 'private FFmpeg configuration lacks required flag: %s\n' \
            "$required_flag" >&2
        exit 1
    }
done

sha256_path() {
    sha256sum "$1" | awk '{print $1}'
}
cat >"$stage/BUILD_PROVENANCE.env" <<EOF
PCM_EAC3_SOURCE_SHA256=$(sha256_path "$project_root/plugin/pcm_eac3.c")
PCM_EAC3_TEST_HEADER_SHA256=$(sha256_path "$project_root/plugin/pcm_eac3_test.h")
PCM_EAC3_SELFTEST_SOURCE_SHA256=$(sha256_path "$project_root/plugin/pcm_eac3_71_selftest.c")
PLUGIN_MAKEFILE_SHA256=$(sha256_path "$project_root/plugin/Makefile")
BUILD_71_SCRIPT_SHA256=$(sha256_path "$project_root/build/build-7.1.sh")
FFMPEG_BUILD_SCRIPT_SHA256=$(sha256_path "$project_root/ffmpeg-private/build.sh")
FFMPEG_CONFIGURE_FLAGS_SHA256=$(sha256_path "$project_root/ffmpeg-private/configure-flags.sh")
FFMPEG_SOURCE_LOCK_SHA256=$(sha256_path "$project_root/ffmpeg-private/sources.lock")
EOF
chmod 0644 \
    "$stage/BUILD_PROVENANCE.env" \
    "$stage/FFMPEG_BUILD_CONFIGURATION.txt"

(
    cd "$stage"
    find . -type l -printf '%P -> %l\n' | sort >PRIVATE_FFMPEG_LINKS
    [[ $(wc -l <PRIVATE_FFMPEG_LINKS) -eq 2 ]]
    grep -Fxq \
        'lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62 -> libavcodec-steamos-eac3-7_1.so.62.30.100' \
        PRIVATE_FFMPEG_LINKS
    grep -Fxq \
        'lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so.60 -> libavutil-steamos-eac3-7_1.so.60.30.100' \
        PRIVATE_FFMPEG_LINKS
    if find lib/private-ffmpeg -maxdepth 1 \
        \( -name 'libavdevice*' -o -name 'libavfilter*' -o \
           -name 'libavformat*' -o -name 'libswresample*' -o \
           -name 'libswscale*' -o -name '*.so' \) \
        -print -quit | grep -q .; then
        printf 'private runtime contains an unreachable DSO or link-time symlink\n' >&2
        exit 1
    fi
    find . -type f \
        ! -name SHA256SUMS \
        ! -name .SHA256SUMS.tmp \
        -print0 | sort -z | xargs -0 sha256sum >.SHA256SUMS.tmp
    mv .SHA256SUMS.tmp SHA256SUMS
    sha256sum --check SHA256SUMS
)

mv "$stage" "$output_dir"
stage=
printf 'DD+ 7.1 locked output: %s\n' "$output_dir"
