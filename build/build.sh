#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
output_dir="${project_root}/.build"

make -C "${project_root}/plugin" clean all

REQUIRE_FFMPEG_7_1_1=1 "${project_root}/tests/run.sh"
"${project_root}/tests/deploy/run.sh"

mkdir -p "${output_dir}"
install -m 0644 \
    "${project_root}/plugin/libasound_module_pcm_steamos_eac3.so" \
    "${output_dir}/libasound_module_pcm_steamos_eac3.so"
"${CC:-cc}" -std=gnu11 -O2 -g \
    -Wall -Wextra -Werror \
    "${project_root}/tests/alsa_longmax_harness.c" \
    $(pkg-config --cflags --libs alsa) \
    -o "${output_dir}/alsa-longmax-harness"

readelf -h "${output_dir}/libasound_module_pcm_steamos_eac3.so" |
    grep -F 'Machine:' |
    grep -F 'Advanced Micro Devices X86-64'
readelf -Ws "${output_dir}/libasound_module_pcm_steamos_eac3.so" |
    grep -F '_snd_pcm_steamos_eac3_open'
ldd "${output_dir}/libasound_module_pcm_steamos_eac3.so" |
    grep -F 'libavcodec.so.61'

(
    cd "${output_dir}"
    sha256sum \
        libasound_module_pcm_steamos_eac3.so \
        alsa-longmax-harness > SHA256SUMS
    sha256sum --check SHA256SUMS
)
