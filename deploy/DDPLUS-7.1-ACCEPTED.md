# Accepted DD+ 7.1 integration

The 7.1 implementation is no longer a dormant design candidate. The accepted
live release is `0.2.0-4c2d1fecbc87-r1`; its plugin checksum is recorded in the
root recovery manifest. It preserves the installed, verified 5.1 profile and
adds `output:hdmi-eac3-surround71` with sink
`alsa_output.pci-0000_03_00.1.hdmi-eac3-surround71`.

`stage-7.1-release.sh` remains deliberately dormant: it validates an archive,
installs an immutable versioned release, and updates only the `candidate`
symlink. Activation is performed separately by `activate-7.1.sh`, with
write-ahead rollback records for `.asoundrc` and the one project-owned
WirePlumber fragment. Profile selection is a third, explicit operation.

The accepted presentation uses:

- 768 kbps independent E-AC-3 5.1 stream;
- 512 kbps dependent four-channel E-AC-3 substream;
- dependent channel map `0x1A00`;
- 48 kHz, eight-channel input in Valve ACP order;
- the exact 7.1 sink map
  `FL,FR,RL,RR,FC,LFE,SL,SR`.

The `r2` packaging revision does not alter the codec design. It binds the
binary to exact source/build hashes, includes complete license and change
records, and prunes unreachable private FFmpeg libraries. Never deploy the
superseded `7cb44fc1c977` candidates.
