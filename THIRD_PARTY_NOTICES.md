# Third-party notices and license scope

This repository contains material under more than one license. The root MIT
license applies only to original build, deployment, recovery, test, and
documentation code. It does not replace the licenses below.

## ALSA-derived E-AC-3 PCM plugin

`plugin/pcm_eac3.c` is derived from ALSA Plugins `a52/pcm_a52.c` at tag
`v1.2.12`, commit `52574cb5ccbb8b546df2759e4b341a20332269b6`:

> Copyright (c) 2006 by Takashi Iwai

The derived plugin remains LGPL-2.1-or-later, preserves the upstream notice,
and is distributed with the complete license in `COPYING.LGPL-2.1`. Local
E-AC-3 work began on 2026-07-30 and the paired-substream 7.1 changes were made
on 2026-08-01; the repository history records their exact authorship and diff.

## Isolated FFmpeg E-AC-3 dependency

The 7.1 runtime dynamically links to an isolated shared-library build of
FFmpeg. The exact parent, dependent-substream work, local corrections, symbol
namespace patch, and resulting source trees are pinned in
`ffmpeg-private/sources.lock`. The upstream dependent-substream patch retains
its author and date. Local patches identify their author, modification date,
and LGPL-2.1-or-later terms.

Production builds disable GPL and nonfree components, disable autodetection,
use shared libraries, and retain FFmpeg's LGPL-2.1-or-later notices. Every
binary release must be published beside its exact complete corresponding
FFmpeg source archive, build configuration, changes diff, license texts, and
checksums.

## Dolby and Valve names

Dolby, Dolby Digital, and Dolby Digital Plus are trademarks of Dolby
Laboratories Licensing Corporation. Steam and SteamOS are trademarks of Valve
Corporation. This is an independent, experimental E-AC-3 interoperability
project. It is not certified, licensed, endorsed, or supported by Dolby or
Valve, and it includes no Dolby or Valve logos.

Source availability and open-source licensing do not grant Dolby certification,
trademark rights, or any separate patent license that may be required in a
particular jurisdiction. Users and redistributors are responsible for their own
compliance review. No Dolby or Valve marks are bundled in the plugin.
