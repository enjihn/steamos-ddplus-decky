#!/usr/bin/env bash

# Production FFmpeg configuration shared by the build and corresponding-source
# package. GPL, nonfree, and version-3-only code are explicitly disabled.
FFMPEG_PRIVATE_CONFIGURE_FLAGS=(
    --disable-autodetect
    --disable-gpl
    --disable-nonfree
    --disable-version3
    --disable-doc
    --disable-debug
    --disable-static
    --enable-shared
    --disable-programs
    --enable-ffmpeg
    --disable-ffplay
    --disable-ffprobe
    --disable-everything
    --enable-avcodec
    --enable-avformat
    --enable-avfilter
    --enable-swresample
    --enable-encoder=eac3,pcm_f32le
    --enable-decoder=eac3,pcm_f32le
    --enable-parser=ac3
    --enable-demuxer=eac3,pcm_f32le
    --enable-muxer=eac3,pcm_f32le
    --enable-protocol=file,pipe
    --enable-filter=aresample,anull
)
