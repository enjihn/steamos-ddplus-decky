#!/usr/bin/env python3
from __future__ import annotations

import array
import math
import subprocess
import sys
import tempfile
from pathlib import Path


PREFIX = Path(sys.argv[1]).resolve()
FFMPEG = PREFIX / "bin" / "ffmpeg"
SAMPLES_PER_FRAME = 1536
FRAME_COUNT = 26


def run(args: list[str], expect_success: bool) -> subprocess.CompletedProcess[bytes]:
    result = subprocess.run(
        [str(FFMPEG), "-hide_banner", "-loglevel", "error", *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if expect_success and result.returncode:
        raise AssertionError(result.stderr.decode(errors="replace"))
    if not expect_success and not result.returncode:
        raise AssertionError(f"command unexpectedly succeeded: {args}")
    return result


def take(bits: str, pos: int, width: int) -> tuple[int, int]:
    return int(bits[pos : pos + width], 2), pos + width


def write_test_pcm(
    path: Path,
    channels: int,
    markers: dict[int, int],
    fallback_markers: dict[int, int] | None = None,
) -> None:
    sample_count = FRAME_COUNT * SAMPLES_PER_FRAME
    planes = [[0.0] * sample_count for _ in range(channels)]
    all_markers = dict(markers)
    if fallback_markers:
        all_markers.update(fallback_markers)
    for channel, frame in all_markers.items():
        start = frame * SAMPLES_PER_FRAME + 384
        frequency = 80.0 if channel == 3 and channels == 6 else 997.0
        for index in range(768):
            envelope = math.sin(math.pi * index / 767.0) ** 2
            planes[channel][start + index] = (
                0.75 * envelope * math.sin(2.0 * math.pi * frequency * index / 48000.0)
            )
    interleaved = array.array("f")
    for sample in range(sample_count):
        interleaved.extend(planes[channel][sample] for channel in range(channels))
    if sys.byteorder != "little":
        interleaved.byteswap()
    path.write_bytes(interleaved.tobytes())


def split_eac3(payload: bytes) -> list[bytes]:
    frames: list[bytes] = []
    pos = 0
    while pos < len(payload):
        assert payload[pos : pos + 2] == b"\x0b\x77", (pos, payload[pos : pos + 2].hex())
        frame_size = 2 * ((int.from_bytes(payload[pos + 2 : pos + 4], "big") & 0x7FF) + 1)
        frames.append(payload[pos : pos + frame_size])
        pos += frame_size
    assert pos == len(payload)
    return frames


def frame_energies(decoded: bytes, channels: int) -> list[list[float]]:
    samples = array.array("f")
    samples.frombytes(decoded)
    if sys.byteorder != "little":
        samples.byteswap()
    assert len(samples) % channels == 0
    samples_per_channel = len(samples) // channels
    energies = [[0.0] * (samples_per_channel // SAMPLES_PER_FRAME) for _ in range(channels)]
    for sample_index in range(samples_per_channel):
        frame = sample_index // SAMPLES_PER_FRAME
        value_base = sample_index * channels
        for channel in range(channels):
            value = samples[value_base + channel]
            energies[channel][frame] += value * value
    return energies


assert FFMPEG.is_file(), FFMPEG
with tempfile.TemporaryDirectory(prefix="eac3-dependent-test.") as temp_name:
    temp = Path(temp_name)
    pcm = temp / "four-channel.f32"
    output = temp / "dependent.eac3"
    pcm.write_bytes(bytes(SAMPLES_PER_FRAME * 4 * 4))

    common = [
        "-f", "f32le", "-ar", "48000", "-ch_layout", "quad",
        "-i", str(pcm), "-frames:a", "1", "-c:a", "eac3", "-b:a", "512k",
        "-dependent_substream", "1",
    ]
    run([*common, "-dep_chanmap", "0x1A00", "-f", "eac3", "-y", str(output)], True)

    payload = output.read_bytes()
    assert len(payload) == 2048
    bits = "".join(f"{byte:08b}" for byte in payload)
    pos = 0
    fields: dict[str, int] = {}
    for name, width in (
        ("sync", 16), ("strmtyp", 2), ("substreamid", 3), ("frmsiz", 11),
        ("fscod", 2), ("numblkscod", 2), ("acmod", 3), ("lfeon", 1),
        ("bsid", 5), ("dialnorm", 5), ("compre", 1), ("compr", 8),
        ("chanmape", 1), ("chanmap", 16), ("mixmdate", 1),
        ("infomdate", 1), ("addbsie", 1),
    ):
        fields[name], pos = take(bits, pos, width)

    assert fields == {
        "sync": 0x0B77,
        "strmtyp": 1,
        "substreamid": 0,
        "frmsiz": 1023,
        "fscod": 0,
        "numblkscod": 3,
        "acmod": 6,
        "lfeon": 0,
        "bsid": 16,
        "dialnorm": 31,
        "compre": 1,
        "compr": 0,
        "chanmape": 1,
        "chanmap": 0x1A00,
        "mixmdate": 0,
        "infomdate": 0,
        "addbsie": 0,
    }
    assert pos == 79

    bad_cases = (
        (["-dep_chanmap", "0x0200"], b"describes 2 channel(s)"),
        (["-dep_chanmap", "0x0001"], b"bits that are not supported"),
        (["-dep_chanmap", "0x1A00", "-copyright", "1"], b"metadata are not supported"),
        (["-dep_chanmap", "0x1A00", "-per_frame_metadata", "1"], b"metadata are not supported"),
    )
    for index, (options, error) in enumerate(bad_cases):
        result = run(
            [*common, *options, "-f", "eac3", "-y", str(temp / f"bad-{index}.eac3")],
            False,
        )
        assert error in result.stderr, result.stderr.decode(errors="replace")

    independent_pcm = temp / "independent.f32"
    dependent_pcm = temp / "dependent.f32"
    independent = temp / "independent.eac3"
    dependent = temp / "paired-dependent.eac3"
    paired = temp / "paired.eac3"
    decoded = temp / "decoded.f32"

    # Canonical 5.1(side) input: FL, FR, FC, LFE, SL, SR. The late SL/SR
    # bursts are sentinels that the dependent replacement channels must hide.
    write_test_pcm(
        independent_pcm,
        6,
        {0: 2, 1: 4, 2: 6, 3: 8},
        {4: 20, 5: 22},
    )
    # quad coded order is FL, FR, BL, BR, overloaded here as Ls, Rs, Lrs, Rrs.
    write_test_pcm(dependent_pcm, 4, {0: 10, 1: 12, 2: 14, 3: 16})

    run([
        "-f", "f32le", "-ar", "48000", "-ch_layout", "5.1(side)",
        "-i", str(independent_pcm), "-frames:a", str(FRAME_COUNT),
        "-c:a", "eac3", "-b:a", "768k", "-f", "eac3", "-y", str(independent),
    ], True)
    run([
        "-f", "f32le", "-ar", "48000", "-ch_layout", "quad",
        "-i", str(dependent_pcm), "-frames:a", str(FRAME_COUNT),
        "-c:a", "eac3", "-b:a", "512k", "-dependent_substream", "1",
        "-dep_chanmap", "0x1A00", "-f", "eac3", "-y", str(dependent),
    ], True)

    independent_frames = split_eac3(independent.read_bytes())
    dependent_frames = split_eac3(dependent.read_bytes())
    assert len(independent_frames) == len(dependent_frames) == FRAME_COUNT
    assert {len(frame) for frame in independent_frames} == {3072}
    assert {len(frame) for frame in dependent_frames} == {2048}
    paired.write_bytes(b"".join(
        frame
        for pair in zip(independent_frames, dependent_frames)
        for frame in pair
    ))

    decode = run([
        "-f", "eac3", "-i", str(paired), "-c:a", "pcm_f32le",
        "-f", "f32le", "-y", str(decoded),
    ], True)
    assert not decode.stderr, decode.stderr.decode(errors="replace")
    energies = frame_energies(decoded.read_bytes(), 8)
    assert len(energies[0]) == FRAME_COUNT

    # FFmpeg's canonical 7.1 raw order is FL, FR, FC, LFE, BL, BR, SL, SR.
    expected_markers = [2, 4, 6, 8, 14, 16, 10, 12]
    fl_peak = max(range(FRAME_COUNT), key=lambda frame: energies[0][frame])
    frame_delay = fl_peak - expected_markers[0]
    assert abs(frame_delay) <= 1, frame_delay
    for channel, marker in enumerate(expected_markers):
        expected = marker + frame_delay
        peak = max(range(FRAME_COUNT), key=lambda frame: energies[channel][frame])
        assert peak == expected, (channel, marker, frame_delay, peak, energies[channel])
        expected_energy = energies[channel][expected]
        other_energy = max(
            energy for frame, energy in enumerate(energies[channel]) if frame != expected
        )
        assert expected_energy > 1e-4
        assert expected_energy > 8.0 * max(other_energy, 1e-12), (
            channel, expected_energy, other_energy
        )

    # Ls/Rs from the dependent stream replace the independent 5.1 downmix.
    for channel, fallback_marker in ((6, 20), (7, 22)):
        replacement = expected_markers[channel] + frame_delay
        fallback = fallback_marker + frame_delay
        assert energies[channel][replacement] > 20.0 * max(energies[channel][fallback], 1e-12)

print("dependent header, rejection, and non-silent paired 7.1 decode tests: PASS")
