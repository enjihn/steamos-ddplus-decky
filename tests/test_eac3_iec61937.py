#!/usr/bin/env python3
"""Unit tests for the independent E-AC-3 IEC 61937 format oracle."""

from __future__ import annotations

import struct
import sys
import unittest
from pathlib import Path


TOOLS_DIR = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS_DIR))

import eac3_iec61937 as burst  # noqa: E402


_NUMBLKSCOD_BY_BLOCKS = {1: 0, 2: 1, 3: 2, 6: 3}


def make_eac3_frame(
    size: int = 128,
    *,
    blocks: int = 6,
    seed: int = 1,
    stream_type: int = 0,
    bsid: int = 16,
    fscod: int = 0,
    fscod2: int = 0,
) -> bytes:
    if size < 6 or size > 4_096 or size % 2:
        raise ValueError("synthetic E-AC-3 frame size must be even and 6..4096")
    if blocks not in _NUMBLKSCOD_BY_BLOCKS:
        raise ValueError("blocks must be one of 1, 2, 3, or 6")

    words_minus_one = size // 2 - 1
    header = bytearray(size)
    header[0:2] = b"\x0b\x77"
    header[2] = (
        ((stream_type & 0x03) << 6)
        | ((words_minus_one >> 8) & 0x07)
    )
    header[3] = words_minus_one & 0xFF
    if fscod == 3:
        header[4] = 0xC0 | ((fscod2 & 0x03) << 4) | 0x0F
    else:
        header[4] = (
            ((fscod & 0x03) << 6)
            | (_NUMBLKSCOD_BY_BLOCKS[blocks] << 4)
            | 0x0F
        )
    header[5] = (bsid & 0x1F) << 3
    for index in range(6, size):
        header[index] = (seed + index * 37) & 0xFF
    return bytes(header)


class FrameParsingTests(unittest.TestCase):
    def test_parses_all_eac3_block_modes(self) -> None:
        for blocks, repeat in ((1, 6), (2, 3), (3, 2), (6, 1)):
            with self.subTest(blocks=blocks):
                info = burst.parse_eac3_frame(
                    make_eac3_frame(blocks=blocks)
                )
                self.assertEqual(info.blocks, blocks)
                self.assertEqual(info.repeat, repeat)
                self.assertEqual(info.bsid, 16)

    def test_reduced_sample_rate_implies_six_blocks(self) -> None:
        info = burst.parse_eac3_frame(
            make_eac3_frame(blocks=1, fscod=3, fscod2=0)
        )
        self.assertEqual(info.blocks, 6)
        self.assertEqual(info.repeat, 1)
        self.assertIsNone(info.numblkscod)

    def test_stream_split_is_header_sized_not_sync_scanned(self) -> None:
        first = make_eac3_frame(size=64, seed=9)
        second = make_eac3_frame(size=96, seed=77)
        self.assertEqual(
            burst.split_eac3_stream(first + second), (first, second)
        )

    def test_rejects_short_header(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "shorter"):
            burst.parse_eac3_frame(b"\x0b\x77\x00")

    def test_rejects_wrong_syncword(self) -> None:
        frame = bytearray(make_eac3_frame())
        frame[0] ^= 0xFF
        with self.assertRaisesRegex(burst.FormatError, "syncword"):
            burst.parse_eac3_frame(frame)

    def test_rejects_reserved_stream_type(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "reserved"):
            burst.parse_eac3_frame(make_eac3_frame(stream_type=3))

    def test_rejects_ac3_bsid(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "not E-AC-3"):
            burst.parse_eac3_frame(make_eac3_frame(bsid=8))

    def test_rejects_out_of_range_eac3_bsid(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "not E-AC-3"):
            burst.parse_eac3_frame(make_eac3_frame(bsid=17))

    def test_rejects_reserved_reduced_rate_code(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "reserved"):
            burst.parse_eac3_frame(
                make_eac3_frame(fscod=3, fscod2=3)
            )

    def test_rejects_truncated_frame(self) -> None:
        frame = make_eac3_frame(size=128)
        with self.assertRaisesRegex(burst.FormatError, "truncated"):
            burst.parse_eac3_frame(frame[:-2])

    def test_rejects_trailing_bytes_for_one_frame(self) -> None:
        frame = make_eac3_frame()
        with self.assertRaisesRegex(burst.FormatError, "declares"):
            burst.parse_eac3_frame(frame + b"\x00\x00")


class BurstPackingTests(unittest.TestCase):
    def test_exact_header_size_type_length_swap_and_padding(self) -> None:
        payload = b"\x0b\x77\x12\x34"
        encoded = burst.pack_iec61937_eac3_payload(payload)
        self.assertEqual(len(encoded), 24_576)
        self.assertEqual(encoded[:8], b"\x72\xf8\x1f\x4e\x15\x00\x04\x00")
        self.assertEqual(encoded[8:12], b"\x77\x0b\x34\x12")
        self.assertEqual(encoded[12:], bytes(24_576 - 12))

    def test_pd_is_bytes_not_ac3_style_bits(self) -> None:
        payload = bytes(range(32))
        encoded = burst.pack_iec61937_eac3_payload(payload)
        _, _, pc, pd = struct.unpack("<4H", encoded[:8])
        self.assertEqual(pc, 0x15)
        self.assertEqual(pd, 32)
        self.assertNotEqual(pd, 32 * 8)

    def test_odd_payload_is_msb_aligned(self) -> None:
        encoded = burst.pack_iec61937_eac3_payload(b"\x0b\x77\xa5")
        self.assertEqual(encoded[8:12], b"\x77\x0b\x00\xa5")
        decoded = burst.unpack_iec61937_eac3_burst(
            encoded, validate_frames=False
        )
        self.assertEqual(decoded.payload, b"\x0b\x77\xa5")

    def test_six_block_frame_round_trip(self) -> None:
        frame = make_eac3_frame(size=640, seed=31)
        encoded = burst.pack_eac3_frames([frame])
        decoded = burst.unpack_iec61937_eac3_burst(encoded)
        self.assertEqual(decoded.payload, frame)
        self.assertEqual(decoded.frames, (frame,))
        self.assertEqual(decoded.frame_info[0].blocks, 6)

    def test_short_block_frames_are_aggregated(self) -> None:
        for blocks, count in ((1, 6), (2, 3), (3, 2)):
            with self.subTest(blocks=blocks):
                frames = tuple(
                    make_eac3_frame(
                        size=64 + index * 2,
                        blocks=blocks,
                        seed=index,
                    )
                    for index in range(count)
                )
                encoded = burst.pack_eac3_frames(frames)
                decoded = burst.unpack_iec61937_eac3_burst(encoded)
                self.assertEqual(decoded.frames, frames)
                self.assertEqual(
                    decoded.payload, b"".join(frames)
                )

    def test_multiple_burst_stream_round_trip(self) -> None:
        frames = tuple(
            make_eac3_frame(size=128 + index * 2, seed=index)
            for index in range(3)
        )
        elementary = b"".join(frames)
        encoded = burst.pack_eac3_stream(elementary)
        self.assertEqual(len(encoded), 3 * burst.EAC3_BURST_BYTES)
        extracted = b"".join(
            burst.unpack_iec61937_eac3_burst(item).payload
            for item in burst.split_iec61937_bursts(encoded)
        )
        self.assertEqual(extracted, elementary)

    def test_rejects_empty_and_oversized_payload(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "empty"):
            burst.pack_iec61937_eac3_payload(b"")
        with self.assertRaisesRegex(burst.FormatError, "maximum"):
            burst.pack_iec61937_eac3_payload(
                bytes(burst.EAC3_MAX_PAYLOAD_BYTES + 1)
            )

    def test_rejects_incomplete_short_block_period(self) -> None:
        frame = make_eac3_frame(blocks=2)
        with self.assertRaisesRegex(burst.FormatError, "needs 3"):
            burst.pack_eac3_frames([frame, frame])
        with self.assertRaisesRegex(burst.FormatError, "incomplete burst"):
            burst.pack_eac3_stream(frame + frame)

    def test_rejects_mixed_block_modes(self) -> None:
        frames = [
            make_eac3_frame(blocks=2, seed=1),
            make_eac3_frame(blocks=3, seed=2),
            make_eac3_frame(blocks=2, seed=3),
        ]
        with self.assertRaisesRegex(burst.FormatError, "mixed"):
            burst.pack_eac3_frames(frames)


class BurstRejectionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.frame = make_eac3_frame(size=128)
        self.valid = burst.pack_eac3_frames([self.frame])

    def mutate_word(self, index: int, value: int) -> bytes:
        changed = bytearray(self.valid)
        struct.pack_into("<H", changed, index * 2, value)
        return bytes(changed)

    def test_rejects_wrong_burst_size(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "expected"):
            burst.unpack_iec61937_eac3_burst(self.valid[:-1])

    def test_rejects_wrong_preamble(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "preamble"):
            burst.unpack_iec61937_eac3_burst(
                self.mutate_word(0, 0x0000)
            )

    def test_rejects_ac3_data_type(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "expected E-AC-3"):
            burst.unpack_iec61937_eac3_burst(
                self.mutate_word(2, 0x0001)
            )

    def test_rejects_zero_pd(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "cannot be zero"):
            burst.unpack_iec61937_eac3_burst(
                self.mutate_word(3, 0)
            )

    def test_rejects_oversized_pd(self) -> None:
        with self.assertRaisesRegex(burst.FormatError, "maximum"):
            burst.unpack_iec61937_eac3_burst(
                self.mutate_word(3, burst.EAC3_MAX_PAYLOAD_BYTES + 1)
            )

    def test_rejects_nonzero_padding(self) -> None:
        changed = bytearray(self.valid)
        changed[-1] = 1
        with self.assertRaisesRegex(burst.FormatError, "non-zero padding"):
            burst.unpack_iec61937_eac3_burst(changed)

    def test_rejects_ac3_style_pd_bits(self) -> None:
        changed = self.mutate_word(3, len(self.frame) * 8)
        with self.assertRaises(burst.FormatError):
            burst.unpack_iec61937_eac3_burst(changed)


class TimingTests(unittest.TestCase):
    def test_carrier_is_exactly_four_times_input_rate(self) -> None:
        self.assertEqual(burst.EAC3_CARRIER_RATIO, 4)
        self.assertEqual(
            burst.carrier_frames_for_input_frames(1_536), 6_144
        )
        self.assertEqual(
            burst.input_frames_for_carrier_frames(6_144), 1_536
        )

    def test_burst_is_one_32ms_audio_period(self) -> None:
        self.assertEqual(
            burst.EAC3_BURST_BYTES
            // burst.IEC61937_CARRIER_FRAME_BYTES,
            burst.IEC61937_CARRIER_PERIOD_FRAMES,
        )
        input_duration = (
            burst.EAC3_INPUT_PERIOD_FRAMES / burst.EAC3_INPUT_RATE
        )
        carrier_duration = (
            burst.IEC61937_CARRIER_PERIOD_FRAMES
            / burst.IEC61937_CARRIER_RATE
        )
        self.assertEqual(input_duration, 0.032)
        self.assertEqual(carrier_duration, input_duration)

    def test_nonintegral_pointer_conversion_is_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "divisible"):
            burst.input_frames_for_carrier_frames(6_143)


if __name__ == "__main__":
    unittest.main()
