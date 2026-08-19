# E-AC-3 IEC 61937 offline tests

These tests validate the wire format independently from the ALSA plugin and do
not access an audio device.

Run the standard-library suite:

```sh
./tests/run.sh
```

If `ffmpeg` is installed, the suite also:

1. encodes four 48 kHz, 5.1 E-AC-3 frames;
2. compares this repository's burst oracle byte-for-byte with FFmpeg's `spdif`
   muxer;
3. extracts the E-AC-3 payload and decodes it back to PCM.

If a C compiler plus the ALSA and FFmpeg development packages are installed,
the suite also links `pcm_eac3.c` into a non-audio test executable. It calls
the production `steamos_eac3_validate_frame()` and
`steamos_eac3_pack_iec61937_le()` seams directly and compares their output to
the independent Python oracle.

Select a specific FFmpeg binary:

```sh
FFMPEG=/path/to/ffmpeg ./tests/run.sh
```

For the pinned ABI acceptance run, require exactly the target release:

```sh
FFMPEG=/path/to/ffmpeg \
REQUIRE_FFMPEG_7_1_1=1 \
./tests/run.sh
```

The oracle can also inspect or convert captured artifacts:

```sh
python3 tools/eac3_iec61937.py \
  wrap input.eac3 output.spdif
python3 tools/eac3_iec61937.py \
  inspect burst output.spdif
python3 tools/eac3_iec61937.py \
  unwrap output.spdif roundtrip.eac3
```

The required carrier timing is explicit in the test contract:

- E-AC-3 input: 48,000 Hz, 1,536 frames per encoded period.
- IEC 61937 carrier: stereo S16_LE at 192,000 Hz.
- One burst: 24,576 bytes, or 6,144 carrier frames.
- Pointer, period, buffer, threshold, and delay accounting therefore use a
  carrier-to-input frame ratio of exactly 4:1.

Format behavior is modeled on FFmpeg 7.1.1
`libavformat/spdifenc.c`, especially `spdif_header_eac3()` and
`spdif_write_packet()`.
