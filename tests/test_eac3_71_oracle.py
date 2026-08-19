#!/usr/bin/env python3
"""Independent contract tests for paired E-AC-3 DD+ 7.1 presentations."""

from __future__ import annotations

import struct
import sys
import unittest
from pathlib import Path


TOOLS_DIR = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS_DIR))

import eac3_71_oracle as eac371  # noqa: E402
import eac3_iec61937 as iec  # noqa: E402


class _BitWriter:
    def __init__(self) -> None:
        self.bits: list[int] = []

    def put(self, count: int, value: int) -> None:
        if value < 0 or value >= (1 << count):
            raise ValueError(f"{value} does not fit in {count} bits")
        self.bits.extend((value >> shift) & 1 for shift in range(count - 1, -1, -1))

    def bytes(self) -> bytes:
        padded = self.bits + [0] * ((-len(self.bits)) % 8)
        return bytes(
            sum(padded[offset + bit] << (7 - bit) for bit in range(8))
            for offset in range(0, len(padded), 8)
        )


def make_frame(
    *,
    dependent: bool,
    size: int,
    substream_id: int = 0,
    fscod: int = 0,
    blocks: int = 6,
    acmod: int | None = None,
    lfeon: bool | None = None,
    compre: bool | None = None,
    chanmape: bool = True,
    chanmap: int = eac371.EAC3_71_CHANMAP,
) -> bytes:
    blocks_code = {1: 0, 2: 1, 3: 2, 6: 3}[blocks]
    if acmod is None:
        acmod = 6 if dependent else 7
    if lfeon is None:
        lfeon = not dependent
    if compre is None:
        compre = dependent

    writer = _BitWriter()
    writer.put(16, 0x0B77)
    writer.put(2, int(dependent))
    writer.put(3, substream_id)
    writer.put(11, size // 2 - 1)
    writer.put(2, fscod)
    writer.put(2, blocks_code)
    writer.put(3, acmod)
    writer.put(1, int(lfeon))
    writer.put(5, 16)  # bsid
    writer.put(5, 31)  # dialnorm
    writer.put(1, int(compre))
    if compre:
        writer.put(8, 0)
    if dependent:
        writer.put(1, int(chanmape))
        if chanmape:
            writer.put(16, chanmap)
    header = writer.bytes()
    return header + bytes(size - len(header))


def valid_pair() -> tuple[bytes, bytes]:
    return (
        make_frame(dependent=False, size=eac371.EAC3_51_FRAME_BYTES),
        make_frame(dependent=True, size=eac371.EAC3_40_FRAME_BYTES),
    )


class PairedPresentationTests(unittest.TestCase):
    def test_pair_round_trips_in_one_exact_burst(self) -> None:
        independent, dependent = valid_pair()
        encoded = eac371.pack_presentation(independent, dependent)
        decoded = eac371.unpack_presentation(encoded)
        self.assertEqual(len(encoded), 24_576)
        self.assertEqual(decoded.independent, independent)
        self.assertEqual(decoded.dependent, dependent)
        self.assertEqual(decoded.payload, independent + dependent)

    def test_pd_is_combined_payload_bytes_and_order_is_preserved(self) -> None:
        independent, dependent = valid_pair()
        encoded = eac371.pack_presentation(independent, dependent)
        pa, pb, pc, pd = struct.unpack("<4H", encoded[:8])
        self.assertEqual((pa, pb, pc), (0xF872, 0x4E1F, 0x0015))
        self.assertEqual(pd, 5_120)
        raw = iec.unswap_payload_words_from_s16le(encoded[8 : 8 + pd], pd)
        self.assertEqual(raw, independent + dependent)
        self.assertEqual(raw[3_072:3_074], b"\x0b\x77")
        self.assertEqual(encoded[8 + pd :], bytes(24_576 - 8 - pd))

    def test_actual_transmitted_chanmap_is_0x1a00(self) -> None:
        _, dependent = valid_pair()
        parsed = eac371.parse_bsi(dependent)
        self.assertTrue(parsed.chanmape)
        self.assertEqual(parsed.chanmap, 0x1A00)
        self.assertEqual(eac371.DEPENDENT_40_CHANNELS, ("SL", "SR", "RL", "RR"))
        self.assertNotEqual(parsed.chanmap, 0x0058)

    def test_exact_rates_blocks_channels_and_bitrates(self) -> None:
        presentation = eac371.validate_presentation(*valid_pair())
        self.assertEqual(presentation.independent_bsi.frame.blocks, 6)
        self.assertEqual(presentation.dependent_bsi.frame.blocks, 6)
        self.assertEqual(presentation.independent_bsi.channels, 6)
        self.assertEqual(presentation.dependent_bsi.channels, 4)
        self.assertEqual(eac371.EAC3_51_FRAME_BYTES * 8 / 0.032, 768_000)
        self.assertEqual(eac371.EAC3_40_FRAME_BYTES * 8 / 0.032, 512_000)

    def test_rejects_missing_swapped_or_extra_pair_members(self) -> None:
        independent, dependent = valid_pair()
        with self.assertRaisesRegex(iec.FormatError, "not independent"):
            eac371.validate_presentation(dependent, independent)
        with self.assertRaisesRegex(iec.FormatError, "expected 5120"):
            eac371.unpack_presentation(
                iec.pack_iec61937_eac3_payload(independent)
            )
        with self.assertRaisesRegex(iec.FormatError, "expected 5120"):
            eac371.unpack_presentation(
                iec.pack_iec61937_eac3_payload(independent + dependent + b"\0\0")
            )

    def test_rejects_pair_identity_and_format_mismatches(self) -> None:
        independent, dependent = valid_pair()
        cases = (
            ("IDs differ", independent, make_frame(dependent=True, size=2_048, substream_id=1)),
            ("not 48 kHz", make_frame(dependent=False, size=3_072, fscod=1), dependent),
            ("six blocks", independent, make_frame(dependent=True, size=2_048, blocks=3)),
            ("not a 5.1", make_frame(dependent=False, size=3_072, acmod=6), dependent),
            ("not 4.0", independent, make_frame(dependent=True, size=2_048, acmod=2)),
        )
        for message, base, extension in cases:
            with self.subTest(message=message), self.assertRaisesRegex(iec.FormatError, message):
                eac371.validate_presentation(base, extension)

    def test_rejects_malformed_dependent_bsi(self) -> None:
        independent, _ = valid_pair()
        cases = (
            ("compre=1", make_frame(dependent=True, size=2_048, compre=False)),
            ("chanmape", make_frame(dependent=True, size=2_048, chanmape=False)),
            ("0x0058", make_frame(dependent=True, size=2_048, chanmap=0x0058)),
            ("not 4.0", make_frame(dependent=True, size=2_048, lfeon=True)),
        )
        for message, extension in cases:
            with self.subTest(message=message), self.assertRaisesRegex(iec.FormatError, message):
                eac371.validate_presentation(independent, extension)

    def test_rejects_wrong_fixed_frame_sizes(self) -> None:
        with self.assertRaisesRegex(iec.FormatError, "independent frame"):
            eac371.validate_presentation(
                make_frame(dependent=False, size=3_070),
                make_frame(dependent=True, size=2_048),
            )
        with self.assertRaisesRegex(iec.FormatError, "dependent frame"):
            eac371.validate_presentation(
                make_frame(dependent=False, size=3_072),
                make_frame(dependent=True, size=2_046),
            )


class PcmRoutingTests(unittest.TestCase):
    def test_acp_input_order_is_explicit(self) -> None:
        self.assertEqual(
            eac371.ACP_71_CHANNELS,
            ("FL", "FR", "RL", "RR", "FC", "LFE", "SL", "SR"),
        )

    def test_eight_unique_impulses_have_expected_destinations(self) -> None:
        expected = {
            "FL": ((0, 1.0),),
            "FR": ((1, 1.0),),
            "RL": ((4, eac371.MINUS_3DB), (8, 1.0)),
            "RR": ((5, eac371.MINUS_3DB), (9, 1.0)),
            "FC": ((2, 1.0),),
            "LFE": ((3, 1.0),),
            "SL": ((4, eac371.MINUS_3DB), (6, 1.0)),
            "SR": ((5, eac371.MINUS_3DB), (7, 1.0)),
        }
        for source_index, label in enumerate(eac371.ACP_71_CHANNELS):
            with self.subTest(channel=label):
                source = [0.0] * 8
                source[source_index] = 1.0
                base, extension = eac371.split_acp_71_sample(source)
                combined = base + extension
                nonzero = tuple(
                    (index, value) for index, value in enumerate(combined) if value
                )
                self.assertEqual(len(nonzero), len(expected[label]))
                for actual, wanted in zip(nonzero, expected[label]):
                    self.assertEqual(actual[0], wanted[0])
                    self.assertAlmostEqual(actual[1], wanted[1])

    def test_independent_only_is_51_downmix_dependent_is_discrete(self) -> None:
        source = (0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8)
        base, extension = eac371.split_acp_71_sample(source)
        self.assertEqual(base[:4], (0.1, 0.2, 0.5, 0.6))
        self.assertAlmostEqual(base[4], (0.3 + 0.7) / 2**0.5)
        self.assertAlmostEqual(base[5], (0.4 + 0.8) / 2**0.5)
        self.assertEqual(extension, (0.7, 0.8, 0.3, 0.4))

    def test_downmix_saturates_without_altering_discrete_channels(self) -> None:
        base, extension = eac371.split_acp_71_sample((0, 0, 1, -1, 0, 0, 1, -1))
        self.assertEqual(base[4:], (1.0, -1.0))
        self.assertEqual(extension, (1.0, -1.0, 1.0, -1.0))

    def test_rejects_non_eight_channel_input(self) -> None:
        with self.assertRaisesRegex(ValueError, "exactly eight"):
            eac371.split_acp_71_sample((0.0,) * 6)


if __name__ == "__main__":
    unittest.main()
