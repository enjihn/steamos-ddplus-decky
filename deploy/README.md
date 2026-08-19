# Deployment and recovery

All integration files are user-local. Valve's stock audio services and files
remain authoritative and unchanged.

## Compatibility boundary

`compatibility.env` pins the exact SteamOS build, architecture, audio package
versions, stock ACP files, Valve WirePlumber fragment, HDMI controller, and
ELD requirements used for acceptance. Do not edit those identities merely to
make a new SteamOS update pass. Rebuild and rerun the complete suite first.

```bash
./check-compatibility.sh
```

## Install the 5.1 prerequisite

The 7.1 activation deliberately builds on the verified 5.1 release and its
rollback state:

```bash
./install.sh \
  --artifact /path/to/libasound_module_pcm_steamos_eac3.so \
  --version VERSION
./verify.sh --installed
```

Without `--reload-audio-stack`, installation is dormant and does not change
the running graph.

## Stage and activate 7.1

Staging validates safe archive paths, every regular-file checksum, the exact
plugin/source identities, ELF namespaces, private loader closure, SONAME links,
self-test, templates, and package revision. It does not alter audio:

```bash
./stage-7.1-release.sh \
  --archive /path/to/steamos-eac3-71-VERSION.tar.gz \
  --sha256 ARCHIVE_SHA256 \
  --version VERSION
```

Activation without a reload is available for file-only inspection; it writes
only transactional, checksummed user-local configuration and leaves the
running graph unchanged:

```bash
./activate-7.1.sh
./verify-7.1.sh --installed
```

For normal deployment, wait for an approved interruption window and activate
with the reload option in one operation. Do not first run the no-reload form:

```bash
./activate-7.1.sh --reload-audio-stack
./select-7.1-profile.sh
./verify-7.1.sh --selected
```

If 7.1 is already activated, use the existing recovery/verification path
rather than running activation again. Never restart WirePlumber alone: both
PipeWire and WirePlumber map `libasound` on the pinned SteamOS build.

## Steam navigation sounds after an audio reload

Games may reconnect while GamepadUI's Chromium audio process retains a stale
connection. First inspect the exact target without changing anything:

```bash
./refresh-steam-audio-ui.sh --check
```

Only after warning the person using the display:

```bash
./refresh-steam-audio-ui.sh --refresh
```

The helper requires exactly one same-user `steamwebhelper` with exact
`-uimode=4`, sends `TERM` only to that PID, and requires a distinct replacement
PID. It never signals Steam, Gamescope, PipeWire, or WirePlumber and is never
run automatically at boot.

## Persistence guard

Install after the active integration and its checksums have been verified:

```bash
./install-persistence-guard.sh
```

Installation only writes user unit files and runs `systemctl --user
daemon-reload`; it does not restart audio. On the next normal WirePlumber
start:

- preflight checks static SteamOS/package/stock-file compatibility;
- drift transactionally renames only `99-steamos-eac3.conf` to a suffix that
  WirePlumber ignores;
- restoration is never automatic and requires exact ownership checks plus a
  passing current compatibility gate;
- poststart respects every noncustom selection;
- a selected custom 5.1/7.1 profile with no exact sink falls back only to stock
  `output:hdmi-stereo`;
- USB/Bluetooth defaults are preserved;
- all failures and timeouts fail open so stock WirePlumber keeps running.

Explicitly restore an audited quarantine without restarting audio:

```bash
~/.local/libexec/steamos-eac3/persistence-guard --restore-quarantine
```

Remove only the guard and its unit relationships:

```bash
./rollback-persistence-guard.sh
```

A quarantine is preserved by default and reported with its checksum.

## 7.1 deactivation and recovery

If 7.1 is inactive in the running graph:

```bash
./deactivate-7.1.sh
```

If 7.1 is selected, warn first and use:

```bash
./deactivate-7.1.sh --reload-audio-stack
```

Interrupted 7.1 file transactions preserve a write-ahead journal. Recover
before any new activation/deactivation attempt:

```bash
./recover-7.1.sh
```

To return from verified 5.1 to stock audio:

```bash
./rollback.sh --reload-audio-stack
```

Versioned artifacts remain recoverable unless `--purge-release` is explicit.
Rollback never modifies stock files. If a compatibility quarantine exists,
choose explicitly between restoring it after a successful rebuild or retaining
it while performing the documented full custom-audio rollback.

## Acceptance gates

Do not call a deployment complete until all applicable checks pass:

- exact active profile and default sink;
- float32, eight channels, 48 kHz, correct channel map;
- only the accepted plugin plus private namespaced `libavcodec`/`libavutil`
  mapped from its immutable release;
- soundbar/receiver explicitly reports DD+ 7.1;
- game audio, test tones, and Steam navigation sounds work;
- an intentional LPCM or external-output choice remains respected;
- reboot restores a working graph or safely falls back to stock HDMI stereo;
- guard rollback and full audio rollback remain independently usable.
