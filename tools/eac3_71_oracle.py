#!/usr/bin/env python3
"""Strict oracle for one standards-shaped E-AC-3 7.1 presentation.

The presentation is exactly two six-block, 48 kHz syncframes in wire order:
an independent 5.1 base followed by a dependent 4.0 replacement stream.  The
dependent stream's transmitted ``chanmap`` is 0x1A00, which identifies the
decoded channel order SL, SR, BL, BR.

This module is independent of the production encoder.  It parses only the
fixed E-AC-3 BSI fields needed to reject malformed pairs, and delegates the
IEC 61937 byte-order and padding rules to the existing independent oracle.
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Sequence, Tuple

import eac3_iec61937 as iec


EAC3_71_CHANMAP = 0x1A00
EAC3_71_PAYLOAD_BYTES = 5_120
EAC3_51_FRAME_BYTES = 3_072
EAC3_40_FRAME_BYTES = 2_048
EAC3_51_BITRATE = 768_000
EAC3_40_BITRATE = 512_000
ACP_71_CHANNELS = ("FL", "FR", "RL", "RR", "FC", "LFE", "SL", "SR")
INDEPENDENT_51_CHANNELS = ("FL", "FR", "FC", "LFE", "SLmix", "SRmix")
DEPENDENT_40_CHANNELS = ("SL", "SR", "RL", "RR")
MINUS_3DB = 1.0 / math.sqrt(2.0)

_CHANNELS_BY_ACMOD = (2, 1, 2, 3, 3, 4, 4, 5)


@dataclass(frozen=True)
class Eac3Bsi:
    frame: iec.Eac3FrameInfo
    acmod: int
    lfeon: bool
    channels: int
    dialnorm: int
    compre: bool
    compr: int | None
    chanmape: bool
    chanmap: int | None


@dataclass(frozen=True)
class Eac371Presentation:
    independent: bytes
    dependent: bytes
    independent_bsi: Eac3Bsi
    dependent_bsi: Eac3Bsi

    @property
    def payload(self) -> bytes:
        return self.independent + self.dependent


class _BitReader:
    def __init__(self, data: bytes) -> None:
        self.data = data
        self.offset = 0

    def read(self, count: int) -> int:
        if count < 0 or self.offset + count > len(self.data) * 8:
            raise iec.FormatError("truncated E-AC-3 BSI header")
        value = 0
        for _ in range(count):
            byte = self.data[self.offset // 8]
            value = (value << 1) | ((byte >> (7 - self.offset % 8)) & 1)
            self.offset += 1
        return value


def parse_bsi(frame: bytes | bytearray | memoryview) -> Eac3Bsi:
    """Parse the fixed BSI prefix through a dependent stream's chanmap."""

    coded = bytes(frame)
    info = iec.parse_eac3_frame(coded)
    bits = _BitReader(coded)
    if bits.read(16) != 0x0B77:
        raise iec.FormatError("E-AC-3 syncword is not 0x0b77")
    bits.read(2)   # strmtyp, already parsed independently
    bits.read(3)   # substreamid
    bits.read(11)  # frmsiz
    fscod = bits.read(2)
    if fscod == 3:
        bits.read(2)  # fscod2
    else:
        bits.read(2)  # numblkscod
    acmod = bits.read(3)
    lfeon = bool(bits.read(1))
    bits.read(5)  # bsid
    dialnorm = bits.read(5)
    compre = bool(bits.read(1))
    compr = bits.read(8) if compre else None

    chanmape = False
    chanmap = None
    if info.stream_type == 1:
        chanmape = bool(bits.read(1))
        if chanmape:
            chanmap = bits.read(16)

    return Eac3Bsi(
        frame=info,
        acmod=acmod,
        lfeon=lfeon,
        channels=_CHANNELS_BY_ACMOD[acmod] + int(lfeon),
        dialnorm=dialnorm,
        compre=compre,
        compr=compr,
        chanmape=chanmape,
        chanmap=chanmap,
    )


def validate_presentation(
    independent: bytes | bytearray | memoryview,
    dependent: bytes | bytearray | memoryview,
) -> Eac371Presentation:
    """Reject anything other than the project's exact 5.1 + 4.0 pair."""

    base = bytes(independent)
    extension = bytes(dependent)
    base_bsi = parse_bsi(base)
    dep_bsi = parse_bsi(extension)

    if base_bsi.frame.stream_type != 0:
        raise iec.FormatError("first E-AC-3 syncframe is not independent")
    if dep_bsi.frame.stream_type != 1:
        raise iec.FormatError("second E-AC-3 syncframe is not dependent")
    if base_bsi.frame.substream_id != dep_bsi.frame.substream_id:
        raise iec.FormatError("independent and dependent substream IDs differ")
    if base_bsi.frame.substream_id != 0:
        raise iec.FormatError("DD+ 7.1 presentation must use substream ID 0")

    for label, bsi in (("independent", base_bsi), ("dependent", dep_bsi)):
        if bsi.frame.fscod != 0:
            raise iec.FormatError(f"{label} syncframe is not 48 kHz")
        if bsi.frame.blocks != 6:
            raise iec.FormatError(f"{label} syncframe does not contain six blocks")

    if len(base) != EAC3_51_FRAME_BYTES:
        raise iec.FormatError(
            f"independent frame is {len(base)} bytes, expected {EAC3_51_FRAME_BYTES}"
        )
    if len(extension) != EAC3_40_FRAME_BYTES:
        raise iec.FormatError(
            f"dependent frame is {len(extension)} bytes, expected {EAC3_40_FRAME_BYTES}"
        )
    if base_bsi.acmod != 7 or not base_bsi.lfeon or base_bsi.channels != 6:
        raise iec.FormatError("independent syncframe is not a 5.1 base")
    if dep_bsi.acmod != 6 or dep_bsi.lfeon or dep_bsi.channels != 4:
        raise iec.FormatError("dependent syncframe is not 4.0")
    if not dep_bsi.compre:
        raise iec.FormatError("final dependent syncframe must set compre=1")
    if not dep_bsi.chanmape:
        raise iec.FormatError("dependent syncframe does not signal chanmape")
    if dep_bsi.chanmap != EAC3_71_CHANMAP:
        actual = "absent" if dep_bsi.chanmap is None else f"0x{dep_bsi.chanmap:04X}"
        raise iec.FormatError(
            f"dependent on-wire chanmap is {actual}, expected 0x{EAC3_71_CHANMAP:04X}"
        )

    return Eac371Presentation(base, extension, base_bsi, dep_bsi)


def pack_presentation(
    independent: bytes | bytearray | memoryview,
    dependent: bytes | bytearray | memoryview,
) -> bytes:
    presentation = validate_presentation(independent, dependent)
    return iec.pack_iec61937_eac3_payload(presentation.payload)


def unpack_presentation(
    burst: bytes | bytearray | memoryview,
) -> Eac371Presentation:
    decoded = iec.unpack_iec61937_eac3_burst(burst, validate_frames=False)
    if len(decoded.payload) != EAC3_71_PAYLOAD_BYTES:
        raise iec.FormatError(
            f"paired payload is {len(decoded.payload)} bytes, "
            f"expected {EAC3_71_PAYLOAD_BYTES}"
        )
    return validate_presentation(
        decoded.payload[:EAC3_51_FRAME_BYTES],
        decoded.payload[EAC3_51_FRAME_BYTES:],
    )


def _clip(sample: float) -> float:
    return max(-1.0, min(1.0, float(sample)))


def split_acp_71_sample(
    sample: Sequence[float],
) -> Tuple[Tuple[float, ...], Tuple[float, ...]]:
    """Map one Valve ACP-order 7.1 sample into the two encoder inputs."""

    if len(sample) != 8:
        raise ValueError("ACP 7.1 sample must contain exactly eight channels")
    fl, fr, rl, rr, fc, lfe, sl, sr = (float(value) for value in sample)
    independent = (
        fl,
        fr,
        fc,
        lfe,
        _clip(MINUS_3DB * sl + MINUS_3DB * rl),
        _clip(MINUS_3DB * sr + MINUS_3DB * rr),
    )
    dependent = (sl, sr, rl, rr)
    return independent, dependent
