# 2026-08-01 private checkpoint

This checkpoint preserves the user-confirmed E-AC-3 7.1 implementation and
adds recovery-focused hardening:

- honest standalone 5.1 and 7.1 source history;
- deterministic `r2` binary and corresponding-source packages;
- exact plugin-to-source/build provenance binding;
- minimal private FFmpeg runtime closure (`libavcodec` and `libavutil` only);
- full FFmpeg license, configuration, and changes records;
- fail-open pre-WirePlumber compatibility quarantine;
- post-WirePlumber exact stock-stereo recovery for missing custom sinks;
- preservation of deliberate LPCM, USB, Bluetooth, and other defaults;
- checksummed guard installation/removal and explicit quarantine restoration;
- narrow, manual-only GamepadUI audio refresh helper;
- redacted live-acceptance and complete recovery documentation.

The existing accepted `r1` archive is not replaced or renamed. Superseded
`7cb44fc1c977` candidates are excluded from the release.

Validated `r2` assets:

- `steamos-eac3-71-0.2.0-4c2d1fecbc87-r2.tar.gz`
  (`a1e0ff978d2a1b214bd9949a188ac68cf9bda3d7e4ada58768fad1a2e1b1ae32`)
- `ffmpeg-steamos-eac3-7_1-source-d604f38ac50f82456829473174f11fce8414d457-r2.tar.gz`
  (`ef021f680442d30b5e9c78edac839f845152e34bebf7d00e0c915da9f8feb351`)

Both were produced twice with byte-identical output. The extracted runtime
passed safe staging, complete checksum coverage, self-test, and simultaneous
stock/private FFmpeg loader checks.
