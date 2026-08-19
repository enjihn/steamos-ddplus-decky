# Live acceptance evidence — 2026-08-01

This report is intentionally redacted: it contains no address, SSH key path,
hardware serial, credential, or personal workstation path.

## Confirmed

- SteamOS exposed `output:hdmi-eac3-surround71` as the active HDMI profile.
- The exact default sink was the project 7.1 sink.
- PipeWire reported float32, eight channels, 48 kHz, with
  `FL,FR,RL,RR,FC,LFE,SL,SR` order.
- The process mapped the accepted ALSA plugin and only its isolated private
  FFmpeg libraries from the immutable release.
- The receiver/soundbar reported Dolby Digital Plus 7.1.
- Test tones were audible.
- Game audio was audible.
- SteamOS/GamepadUI navigation sounds were audible after the validated,
  narrow GamepadUI webhelper refresh.
- The user explicitly reported the resulting configuration was working well.

## Preserved boundaries

- Valve's PipeWire, WirePlumber, Gamescope, Steam, and CEC executables remain
  stock.
- No custom PipeWire SPA directory or global library-path override is active.
- The 5.1 release remains a checksummed rollback anchor.
- The golden `r1` runtime and source archive remain immutable.

## Still required for cold-start acceptance

- Stage the separately versioned hardened `r2` release without replacing `r1`.
- Install the fail-open compatibility guard without restarting audio.
- Perform one warned, user-approved reboot.
- Confirm exact 7.1 restoration or safe stock-stereo fallback.
- Reconfirm receiver format, UI audio, game audio, channel map, private-library
  mappings, and guard rollback after boot.
