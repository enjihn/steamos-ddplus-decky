# Deployment source evidence

## Absolute ACP profile-set path

This integration deliberately gives `device.profile-set` an absolute filename
inside the user-local `current` release. That behavior is supported by the
pinned PipeWire 1.6.4 source:

- `spa/plugins/alsa/acp/compat.c:get_data_path()` passes the requested
  profile-set filename to `pa_maybe_prefix_path()`.
- `spa/plugins/alsa/acp/compat.h:pa_maybe_prefix_path()` returns an absolute
  filename unchanged and only prefixes relative filenames.

Pinned source:

- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/acp/compat.c>
- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/acp/compat.h>

The custom profile itself includes Valve's complete stock profile by the
absolute path
`/usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf`. It does not
change `PA_ALSA_DATA_DIR`, `ACP_PROFILES_DIR`, or any SPA search path.

## Playback start and priming

PipeWire 1.6.4 sets ALSA's top-level start threshold to `LONG_MAX`, which is
the manual-start sentinel. During prepare it writes
`start-delay + threshold + headroom` frames of silence, and a positive
`api.alsa.start-delay` then requests explicit start. The E-AC-3 node uses a
1536-frame start delay, exactly one complete frame at the public 48 kHz PCM:

- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/alsa-pcm.c#L2600-L2612>
- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/alsa-pcm.c#L2730-L2748>
- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/alsa-pcm.c#L3325-L3334>
- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/alsa-pcm.c#L3935-L3942>

The E-AC-3 ioplug therefore maps a logical manual-start threshold to the
slave PCM's own boundary instead of multiplying the sentinel by four.

PipeWire also hard-codes a 2048-frame minimum runtime delay for PCM device
strings containing `a52:` or `dca`. The separate `steamos_eac3` name does not
match that internal special case, so its exact-node rule supplies
`api.alsa.headroom = 2048` explicitly:

- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/alsa-pcm.c#L2515-L2527>
- <https://github.com/PipeWire/pipewire/blob/1.6.4/spa/plugins/alsa/alsa-pcm.c#L2099-L2135>

## Why the complete user audio stack must restart

A read-only inspection of the pinned SteamOS target on 2026-07-29 found:

- WirePlumber mapped `/usr/lib/spa-0.2/alsa/libspa-alsa.so`,
  `/usr/lib/libasound.so.2.0.0`, and the active stock
  `/usr/lib/alsa-lib/libasound_module_pcm_a52.so`.
- PipeWire also mapped all three of those libraries.
- pipewire-pulse mapped none of those three audio-device libraries.
- PipeWire and WirePlumber had both started before the managed `.asoundrc` was
  created.

An isolated alsa-lib 1.2.14 test then created the managed `.asoundrc` after
the process had loaded its global configuration. `snd_config_update()` did
not add the new PCM to that existing process. A WirePlumber-only restart can
therefore list the ACP profile while the old PipeWire process still reports
`Unknown PCM steamos_eac3` when it tries to create the sink.

First activation, plugin upgrades, and live rollback consequently use one
ordered systemd transaction for:

- `pipewire.service`
- `wireplumber.service`
- `pipewire-pulse.service`

The scripts require new live PIDs, the exact HDMI card, the complete stock
profile set, and the custom profile before accepting the restart. Selection
then additionally requires the exact DD+ sink to exist. Steam and Gamescope
are not restarted.

Installation remains dormant by default. No audio process is restarted until
`--reload-audio-stack` is explicitly supplied.
