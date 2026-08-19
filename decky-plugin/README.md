# SteamOS DD+

Adds Dolby Digital Plus 5.1 and 7.1 as optional HDMI/eARC profiles while
preserving Valve's Stereo, 5.1 LPCM, and 7.1 LPCM choices.

Open the plugin, install against the detected soundbar/receiver, then select
any of the five formats. Installation and removal are transactional and touch
only user-local files. The plugin never edits SteamOS files under `/usr` and
never automatically selects a DD+ mode.

Requirements: x86_64 SteamOS, Decky Loader, and a live HDMI/eARC endpoint that
advertises E-AC-3 7.1 at 48 kHz. Installation briefly restarts the user audio
stack and restores the previous profile afterward.

This is an independent experimental interoperability project. It is not
certified, licensed, endorsed, or supported by Dolby Laboratories or Valve.
See the repository README and third-party notices for source, validation,
rollback, and licensing details.
