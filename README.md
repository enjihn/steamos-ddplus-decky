# SteamOS DD+ for Decky Loader

SteamOS DD+ adds two optional HDMI/eARC output formats to SteamOS:

- Dolby Digital Plus 5.1
- Dolby Digital Plus 7.1

The Decky panel also exposes Valve's existing Stereo, 5.1 LPCM, and 7.1 LPCM
profiles. You can switch among all five without reinstalling anything.

This project is independent and experimental. It is not certified, licensed,
endorsed, or supported by Dolby Laboratories or Valve.

## What stays stock

The plugin does not replace or edit files under `/usr`. It keeps Valve's
PipeWire, WirePlumber, ALSA profile data, Steam, Gamescope, CEC, and LPCM
implementations intact. Its generated profile set begins by including Valve's
stock `hdmi-ac3.conf`, then appends only the two DD+ profiles.

All integration files are user-local:

- `~/.local/share/steamos-ddplus-decky/`
- Decky's plugin data directory
- one checksummed block in `~/.asoundrc`
- `~/.config/wireplumber/wireplumber.conf.d/99-steamos-ddplus-decky.conf`

Removal verifies ownership, selects a stock output if DD+ is active, removes
only those files, restarts the user audio stack, and confirms the stock
profiles returned.

## Requirements

- x86_64 SteamOS
- Decky Loader
- an HDMI/eARC endpoint whose live ELD advertises E-AC-3 at 48 kHz with eight
  channels and a compatible 7.1 speaker allocation
- Valve's stock HDMI ACP profile set at
  `/usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf`

The plugin discovers the active ALSA card and HDMI PCM instead of hard-coding a
PCI address or device number. It refuses installation when the endpoint does
not confirm both DD+ modes.

## Install

Download `steamos-ddplus-decky-1.0.0-beta.1.zip` from the latest GitHub release and
install the ZIP through Decky Loader's developer/plugin installer. Open
**SteamOS DD+**, choose the detected soundbar/receiver, and select **Install**.

Installation briefly restarts PipeWire, WirePlumber, and PipeWire Pulse. The
previously selected stock profile is restored after the new graph is verified;
the plugin never automatically chooses DD+.

This first public build is a prerelease. The underlying DD+ runtime is the
accepted Steam Machine build, while the portable Decky discovery and installer
have automated Linux coverage but still need clean-machine hardware acceptance
across more HDMI/eARC endpoints.

If the machine already has a manually installed `steamos_eac3` integration,
remove that legacy integration before installing this plugin. The installer
refuses to overwrite audio configuration it does not own.

## Audio formats

| Decky choice | Transport |
| --- | --- |
| Stereo (stock) | Valve LPCM stereo |
| 5.1 LPCM (stock) | Valve uncompressed 5.1 |
| 7.1 LPCM (stock) | Valve uncompressed 7.1 |
| Dolby Digital Plus 5.1 | 768 kbps independent E-AC-3 |
| Dolby Digital Plus 7.1 | 768 kbps independent E-AC-3 plus a 512 kbps dependent substream |

The 7.1 presentation uses dependent channel map `0x1A00` and accepts
`FL,FR,RL,RR,FC,LFE,SL,SR` from PipeWire.

## Build and test

The codec runtime is built in the existing pinned x86_64 Arch/Lima environment:

```bash
./build/build-in-lima.sh --7.1
```

Build the Decky release from the accepted runtime and its exact corresponding
source archive:

```bash
./decky-plugin/scripts/build_release.sh \
  --runtime-archive artifacts/steamos-eac3-71-0.2.0-4c2d1fecbc87-r2.tar.gz \
  --source-archive artifacts/ffmpeg-steamos-eac3-7_1-source-d604f38ac50f82456829473174f11fce8414d457-r2.tar.gz
```

The release builder verifies the accepted runtime, corresponding-source and
plugin hashes, runs Python and frontend tests, and emits a deterministic Decky
ZIP plus `SHA256SUMS` under `release/`.

The older scripts under `deploy/` are retained as implementation provenance and
test fixtures. Public installs should use the Decky package, not those scripts.

## Proven implementation

The bundled encoder is the same accepted DD+ implementation whose plugin
SHA-256 is
`4c2d1fecbc87a8000d34006f4c562ca0eba5356adcafae7e97f81cd75cf730a4`.
On the original Steam Machine, the soundbar reported DD+ 7.1 and game audio,
test tones, Steam navigation sounds, and the eight-channel PipeWire graph were
confirmed. A different HDMI chain still requires its own acoustic channel
test; an ELD capability claim is not proof of physical speaker wiring.

## Licensing

Original Decky, deployment, recovery, build, test, and documentation code is
MIT licensed. The ALSA-derived PCM plugin and isolated FFmpeg build remain
LGPL-2.1-or-later. Every binary release is paired with the exact corresponding
source archive, configuration, change records, notices, and checksums. See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
