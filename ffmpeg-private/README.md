# Private FFmpeg E-AC-3 dependent-substream source

This directory prepares and builds the private FFmpeg dependency used by the
SteamOS DD+ 7.1 encoder. It does not install on a live machine, replace the
system FFmpeg, or select an audio profile.

The source is reproducible from four immutable identities in `sources.lock`:

1. FFmpeg parent commit `8518599cd135ce3cbad903197e9573ed48fbd9fb`.
2. PR 21668 head `92cf6e8cf4a00ae9c63ab13a05f773c1a71611c7`, vendored as
   `patches/0001-upstream-pr-21668.patch` with SHA-256
   `ec6f85bc87734ff20c60af537371fe8cbd89deadf62e2215d433f2b878e77852`.
3. The local correction patch in `patches/0002-dependent-substream-corrections.patch`.
4. The private symbol-version namespace patch in
   `patches/0003-private-symbol-version-namespace.patch`.

`prepare-source.sh` verifies the parent tree, all three patch hashes, the PR
tree, the encoder-correction tree, and the final isolated Git tree. The URL is
provenance only; rebuilds never download the mutable PR endpoint.

## Corrections carried here

- Counts the exact fixed header syntax emitted by dependent streams: the
  `compre/compr` word and `chanmape/chanmap` add 25 bits to a six-block BSI,
  while independent-only converter exponent syntax is removed.
- Omits the independent-only converter-SNR flag from every dependent audio
  block and from fixed-bit accounting. Emitting that extra bit corrupts
  non-silent paired streams after the first block.
- Excludes suppressed mixing and informational metadata from variable bit
  accounting, rejects requests for that metadata, and rejects per-frame
  metadata in dependent mode.
- Validates the individual Ls and Rs channel-location bits in addition to the
  Lrs/Rrs pair. The required four-channel on-wire map is `0x1A00`.
- Preserves `compre=1`, `compr=0`, `strmtyp=1`, `substreamid=0`, and six-block
  output in the tested 48 kHz / 512 kbit/s configuration.
- Renames every FFmpeg ELF symbol-version node into the
  `*_STEAMOS_EAC3_7_1_*` namespace. This prevents a globally loaded stock
  FFmpeg from interposing on the private plugin even though the C symbol names
  are necessarily the same.

## Build

On Linux with `git`, `nasm` (x86-64), `patchelf`, binutils, a C toolchain, and
Python 3:

```sh
./build.sh
```

The default output prefix is:

```text
ffmpeg-private/.build/prefix/d604f38ac50f82456829473174f11fce8414d457
```

Override it with `FFMPEG_PRIVATE_PREFIX=/absolute/path`. The build has
autodetection disabled and uses the FFmpeg build suffix
`-steamos-eac3-7_1`. Consequently its ELF SONAMEs, pkg-config package names,
and GNU symbol-version nodes cannot resolve to SteamOS's stock FFmpeg.

After installation `patchelf` sets the ELF RUNPATH exactly origin-relative for
both placements: `$ORIGIN:$ORIGIN/../lib`. No absolute build prefix is
embedded. `build.sh` runs `audit-elf.sh`, which rejects unsuffixed FFmpeg
dependencies, stock or missing symbol-version definitions, non-origin
RUNPATHs, unresolved libraries, and private dependencies resolved outside the
prefix.

For a consumer build:

```sh
export PKG_CONFIG_PATH="/absolute/prefix/lib/pkgconfig"
pkg-config --cflags --libs \
  libavcodec-steamos-eac3-7_1 \
  libavutil-steamos-eac3-7_1 \
  libswresample-steamos-eac3-7_1
```

That is the complete private build prefix available to development consumers.
The released ALSA runtime is deliberately smaller: its recursively verified
dependency closure contains only private `libavcodec` and `libavutil`, so the
packager excludes `libswresample` and every other unreachable FFmpeg family.

The consumer executable or module must also carry
`-Wl,--enable-new-dtags,-rpath,'$ORIGIN/path-to-private-lib'`, or use an
origin-safe launcher that resolves only this prefix. Do not use `LD_PRELOAD`
or a global `LD_LIBRARY_PATH`.

## Tests

`tests/run.sh` always verifies locks and patch contracts. With a built prefix
it also encodes one dependent frame, parses its BSI bit by bit, exercises
wrong-map and metadata rejection paths, then interleaves independent and
dependent frames and decodes the pair to discrete 7.1. Channel-position
impulses verify all eight output channels and verify replacement of the
independent stream's side-surround downmix:

```sh
./tests/run.sh .build/prefix/d604f38ac50f82456829473174f11fce8414d457
```

The standalone dependent frame is deliberately not treated as a complete 7.1
presentation. Pairing, independent-stream downmix, IEC 61937 packing, and
hardware acceptance belong to the higher-level integration.
