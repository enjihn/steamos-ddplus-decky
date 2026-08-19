#!/usr/bin/env python3
"""Independent E-AC-3 IEC 61937 reference packer and validator.

This module intentionally does not import or call the ALSA plugin.  It is a
small, standard-library-only oracle for the format emitted by FFmpeg 7.1.1's
``spdif`` muxer:

* E-AC-3 data type 0x15
* 24,576-byte burst repetition period
* Pd expressed in payload bytes (unlike AC-3, where Pd is in bits)
* payload words byte-swapped for an S16_LE carrier

It is suitable for unit tests, artifact inspection, and byte-for-byte
comparison with an independently built plugin helper.
"""

from __future__ import annotations

import argparse
import json
import struct
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Iterable, List, Sequence, Tuple


IEC61937_SYNCWORD1 = 0xF872
IEC61937_SYNCWORD2 = 0x4E1F
IEC61937_EAC3 = 0x0015
BURST_HEADER_BYTES = 8
EAC3_BURST_BYTES = 24_576
EAC3_MAX_PAYLOAD_BYTES = EAC3_BURST_BYTES - BURST_HEADER_BYTES

EAC3_INPUT_RATE = 48_000
EAC3_INPUT_PERIOD_FRAMES = 1_536
IEC61937_CARRIER_RATE = 192_000
IEC61937_CARRIER_CHANNELS = 2
IEC61937_CARRIER_SAMPLE_BYTES = 2
IEC61937_CARRIER_FRAME_BYTES = (
    IEC61937_CARRIER_CHANNELS * IEC61937_CARRIER_SAMPLE_BYTES
)
IEC61937_CARRIER_PERIOD_FRAMES = (
    EAC3_BURST_BYTES // IEC61937_CARRIER_FRAME_BYTES
)
EAC3_CARRIER_RATIO = IEC61937_CARRIER_RATE // EAC3_INPUT_RATE

_BLOCKS_BY_NUMBLKSCOD = (1, 2, 3, 6)


class FormatError(ValueError):
    """Raised when an E-AC-3 frame or IEC 61937 burst is malformed."""


@dataclass(frozen=True)
class Eac3FrameInfo:
    frame_size: int
    blocks: int
    repeat: int
    stream_type: int
    substream_id: int
    bsid: int
    fscod: int
    numblkscod: int | None


@dataclass(frozen=True)
class Eac3Burst:
    payload: bytes
    frames: Tuple[bytes, ...]
    frame_info: Tuple[Eac3FrameInfo, ...]
    data_type: int = IEC61937_EAC3
    burst_bytes: int = EAC3_BURST_BYTES

    @property
    def payload_bytes(self) -> int:
        return len(self.payload)


def _as_bytes(data: bytes | bytearray | memoryview, label: str) -> bytes:
    try:
        return bytes(data)
    except (TypeError, ValueError) as exc:
        raise TypeError(f"{label} must be bytes-like") from exc


def _parse_eac3_header(
    data: bytes | bytearray | memoryview,
) -> Eac3FrameInfo:
    frame = _as_bytes(data, "frame")
    if len(frame) < 6:
        raise FormatError("E-AC-3 frame is shorter than the six-byte fixed header")
    if frame[0:2] != b"\x0b\x77":
        raise FormatError("E-AC-3 syncword is not 0x0b77")

    stream_type = frame[2] >> 6
    if stream_type == 3:
        raise FormatError("E-AC-3 stream type 3 is reserved")

    substream_id = (frame[2] >> 3) & 0x07
    frame_words_minus_one = ((frame[2] & 0x07) << 8) | frame[3]
    frame_size = (frame_words_minus_one + 1) * 2
    if frame_size < 6:
        raise FormatError("declared E-AC-3 frame size is smaller than its header")

    fscod = frame[4] >> 6
    if fscod == 3:
        fscod2 = (frame[4] >> 4) & 0x03
        if fscod2 == 3:
            raise FormatError("E-AC-3 reduced-rate sample-rate code is reserved")
        numblkscod = None
        blocks = 6
    else:
        numblkscod = (frame[4] >> 4) & 0x03
        blocks = _BLOCKS_BY_NUMBLKSCOD[numblkscod]

    bsid = frame[5] >> 3
    if not 11 <= bsid <= 16:
        raise FormatError(
            f"bit-stream identification {bsid} is not E-AC-3 (expected 11..16)"
        )

    return Eac3FrameInfo(
        frame_size=frame_size,
        blocks=blocks,
        repeat=6 // blocks,
        stream_type=stream_type,
        substream_id=substream_id,
        bsid=bsid,
        fscod=fscod,
        numblkscod=numblkscod,
    )


def parse_eac3_frame(
    data: bytes | bytearray | memoryview,
    *,
    require_exact_size: bool = True,
) -> Eac3FrameInfo:
    """Parse and validate one E-AC-3 syncframe.

    With ``require_exact_size=False``, trailing bytes are allowed.  This mode
    is only intended for walking a concatenated elementary stream.
    """

    frame = _as_bytes(data, "frame")
    info = _parse_eac3_header(frame)
    if len(frame) < info.frame_size:
        raise FormatError(
            f"truncated E-AC-3 frame: header declares {info.frame_size} bytes, "
            f"only {len(frame)} are present"
        )
    if require_exact_size and len(frame) != info.frame_size:
        raise FormatError(
            f"E-AC-3 frame has {len(frame)} bytes but declares {info.frame_size}"
        )
    return info


def split_eac3_stream(
    data: bytes | bytearray | memoryview,
) -> Tuple[bytes, ...]:
    """Split a header-aligned E-AC-3 elementary stream into syncframes."""

    stream = _as_bytes(data, "stream")
    if not stream:
        raise FormatError("E-AC-3 stream is empty")

    frames: List[bytes] = []
    offset = 0
    while offset < len(stream):
        info = parse_eac3_frame(stream[offset:], require_exact_size=False)
        end = offset + info.frame_size
        if end > len(stream):
            raise FormatError(
                f"truncated E-AC-3 frame at offset {offset}: "
                f"needs {info.frame_size} bytes"
            )
        frame = stream[offset:end]
        parse_eac3_frame(frame)
        frames.append(frame)
        offset = end
    return tuple(frames)


def swap_payload_words_for_s16le(
    payload: bytes | bytearray | memoryview,
) -> bytes:
    """Convert big-endian coded bytes to S16_LE carrier byte order.

    FFmpeg byte-swaps every complete 16-bit payload word.  A final lone byte is
    placed in the most-significant byte of a zero-padded 16-bit word.
    """

    source = _as_bytes(payload, "payload")
    swapped = bytearray((len(source) + 1) & ~1)
    even_bytes = len(source) & ~1
    for offset in range(0, even_bytes, 2):
        swapped[offset] = source[offset + 1]
        swapped[offset + 1] = source[offset]
    if len(source) & 1:
        swapped[-2] = 0
        swapped[-1] = source[-1]
    return bytes(swapped)


def unswap_payload_words_from_s16le(
    carrier_payload: bytes | bytearray | memoryview,
    payload_bytes: int,
) -> bytes:
    """Reverse :func:`swap_payload_words_for_s16le` with strict padding checks."""

    wire = _as_bytes(carrier_payload, "carrier payload")
    if payload_bytes < 0:
        raise FormatError("payload byte count cannot be negative")
    wire_bytes = (payload_bytes + 1) & ~1
    if len(wire) != wire_bytes:
        raise FormatError(
            f"carrier payload has {len(wire)} bytes, expected {wire_bytes}"
        )
    if payload_bytes & 1 and wire[-2] != 0:
        raise FormatError("odd E-AC-3 payload is not MSB-aligned in its final word")

    unswapped = bytearray(wire_bytes)
    for offset in range(0, wire_bytes, 2):
        unswapped[offset] = wire[offset + 1]
        unswapped[offset + 1] = wire[offset]
    return bytes(unswapped[:payload_bytes])


def pack_iec61937_eac3_payload(
    payload: bytes | bytearray | memoryview,
) -> bytes:
    """Pack one already-aggregated E-AC-3 payload into an S16_LE burst."""

    coded = _as_bytes(payload, "payload")
    if not coded:
        raise FormatError("E-AC-3 payload is empty")
    if len(coded) > EAC3_MAX_PAYLOAD_BYTES:
        raise FormatError(
            f"E-AC-3 payload is {len(coded)} bytes; maximum is "
            f"{EAC3_MAX_PAYLOAD_BYTES}"
        )

    preamble = struct.pack(
        "<4H",
        IEC61937_SYNCWORD1,
        IEC61937_SYNCWORD2,
        IEC61937_EAC3,
        len(coded),
    )
    wire_payload = swap_payload_words_for_s16le(coded)
    padding_bytes = EAC3_BURST_BYTES - len(preamble) - len(wire_payload)
    if padding_bytes < 0:
        raise FormatError("E-AC-3 payload does not fit in one IEC 61937 burst")
    return preamble + wire_payload + bytes(padding_bytes)


def _validate_complete_audio_period(
    frames: Sequence[bytes | bytearray | memoryview],
) -> Tuple[Tuple[bytes, ...], Tuple[Eac3FrameInfo, ...]]:
    if not frames:
        raise FormatError("an E-AC-3 burst must contain at least one syncframe")

    normalized = tuple(_as_bytes(frame, "frame") for frame in frames)
    infos = tuple(parse_eac3_frame(frame) for frame in normalized)
    expected_count = infos[0].repeat
    if len(normalized) != expected_count:
        raise FormatError(
            f"{infos[0].blocks}-block E-AC-3 mode needs {expected_count} "
            f"syncframe(s) per burst, got {len(normalized)}"
        )
    if any(info.blocks != infos[0].blocks for info in infos[1:]):
        raise FormatError("mixed E-AC-3 block modes cannot share one burst")
    if sum(info.blocks for info in infos) != 6:
        raise FormatError("E-AC-3 burst does not represent exactly six audio blocks")
    return normalized, infos


def pack_eac3_frames(
    frames: Sequence[bytes | bytearray | memoryview],
) -> bytes:
    """Validate and pack exactly one six-block E-AC-3 audio period."""

    normalized, _ = _validate_complete_audio_period(frames)
    return pack_iec61937_eac3_payload(b"".join(normalized))


def pack_eac3_stream(
    data: bytes | bytearray | memoryview,
) -> bytes:
    """Pack a complete E-AC-3 elementary stream into consecutive bursts."""

    frames = split_eac3_stream(data)
    bursts: List[bytes] = []
    pending: List[bytes] = []
    expected_count = 0
    expected_blocks = 0

    for frame in frames:
        info = parse_eac3_frame(frame)
        if not pending:
            expected_count = info.repeat
            expected_blocks = info.blocks
        elif info.blocks != expected_blocks:
            raise FormatError("E-AC-3 block mode changed inside a pending burst")
        pending.append(frame)
        if len(pending) == expected_count:
            bursts.append(pack_eac3_frames(pending))
            pending = []
            expected_count = 0
            expected_blocks = 0

    if pending:
        raise FormatError(
            f"E-AC-3 stream ends with an incomplete burst "
            f"({len(pending)}/{expected_count} syncframes)"
        )
    return b"".join(bursts)


def unpack_iec61937_eac3_burst(
    data: bytes | bytearray | memoryview,
    *,
    validate_frames: bool = True,
) -> Eac3Burst:
    """Validate and extract one 24,576-byte S16_LE E-AC-3 burst."""

    burst = _as_bytes(data, "burst")
    if len(burst) != EAC3_BURST_BYTES:
        raise FormatError(
            f"IEC 61937 E-AC-3 burst is {len(burst)} bytes; "
            f"expected {EAC3_BURST_BYTES}"
        )

    pa, pb, pc, pd = struct.unpack("<4H", burst[:BURST_HEADER_BYTES])
    if pa != IEC61937_SYNCWORD1 or pb != IEC61937_SYNCWORD2:
        raise FormatError(
            f"invalid IEC 61937 sync preamble 0x{pa:04x}, 0x{pb:04x}"
        )
    if pc != IEC61937_EAC3:
        raise FormatError(
            f"IEC 61937 data type is 0x{pc:04x}; expected E-AC-3 0x0015"
        )
    if pd == 0:
        raise FormatError("IEC 61937 E-AC-3 Pd cannot be zero")
    if pd > EAC3_MAX_PAYLOAD_BYTES:
        raise FormatError(
            f"IEC 61937 E-AC-3 Pd is {pd}; maximum is "
            f"{EAC3_MAX_PAYLOAD_BYTES}"
        )

    wire_payload_bytes = (pd + 1) & ~1
    payload_end = BURST_HEADER_BYTES + wire_payload_bytes
    payload = unswap_payload_words_from_s16le(
        burst[BURST_HEADER_BYTES:payload_end], pd
    )
    if any(burst[payload_end:]):
        raise FormatError("IEC 61937 E-AC-3 burst has non-zero padding")

    if validate_frames:
        frames = split_eac3_stream(payload)
        normalized, infos = _validate_complete_audio_period(frames)
    else:
        normalized = ()
        infos = ()
    return Eac3Burst(payload=payload, frames=normalized, frame_info=infos)


def split_iec61937_bursts(
    data: bytes | bytearray | memoryview,
) -> Tuple[bytes, ...]:
    stream = _as_bytes(data, "burst stream")
    if not stream:
        raise FormatError("IEC 61937 burst stream is empty")
    if len(stream) % EAC3_BURST_BYTES:
        raise FormatError(
            f"IEC 61937 stream size {len(stream)} is not a multiple of "
            f"{EAC3_BURST_BYTES}"
        )
    return tuple(
        stream[offset : offset + EAC3_BURST_BYTES]
        for offset in range(0, len(stream), EAC3_BURST_BYTES)
    )


def carrier_frames_for_input_frames(input_frames: int) -> int:
    if input_frames < 0:
        raise ValueError("input frame count cannot be negative")
    return input_frames * EAC3_CARRIER_RATIO


def input_frames_for_carrier_frames(carrier_frames: int) -> int:
    if carrier_frames < 0:
        raise ValueError("carrier frame count cannot be negative")
    if carrier_frames % EAC3_CARRIER_RATIO:
        raise ValueError(
            f"carrier frame count must be divisible by {EAC3_CARRIER_RATIO}"
        )
    return carrier_frames // EAC3_CARRIER_RATIO


def _read(path: str) -> bytes:
    if path == "-":
        return sys.stdin.buffer.read()
    return Path(path).read_bytes()


def _write(path: str, data: bytes) -> None:
    if path == "-":
        sys.stdout.buffer.write(data)
    else:
        Path(path).write_bytes(data)


def _frame_info_dict(info: Eac3FrameInfo) -> dict:
    return asdict(info)


def _command_wrap(args: argparse.Namespace) -> None:
    _write(args.output, pack_eac3_stream(_read(args.input)))


def _command_unwrap(args: argparse.Namespace) -> None:
    payloads = [
        unpack_iec61937_eac3_burst(burst).payload
        for burst in split_iec61937_bursts(_read(args.input))
    ]
    _write(args.output, b"".join(payloads))


def _command_inspect(args: argparse.Namespace) -> None:
    raw = _read(args.input)
    if args.kind == "eac3":
        frames = split_eac3_stream(raw)
        result = {
            "kind": "eac3",
            "bytes": len(raw),
            "frames": [_frame_info_dict(parse_eac3_frame(f)) for f in frames],
        }
    else:
        bursts = [
            unpack_iec61937_eac3_burst(burst)
            for burst in split_iec61937_bursts(raw)
        ]
        result = {
            "kind": "iec61937-eac3-s16le",
            "bytes": len(raw),
            "bursts": [
                {
                    "burst_bytes": burst.burst_bytes,
                    "data_type": burst.data_type,
                    "payload_bytes": burst.payload_bytes,
                    "frames": [
                        _frame_info_dict(info) for info in burst.frame_info
                    ],
                }
                for burst in bursts
            ],
        }
    json.dump(result, sys.stdout, indent=2, sort_keys=True)
    sys.stdout.write("\n")


def _argument_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Pack, unpack, and inspect E-AC-3 IEC 61937 bursts"
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    wrap = subparsers.add_parser(
        "wrap", help="wrap an E-AC-3 elementary stream as S16_LE IEC 61937"
    )
    wrap.add_argument("input", help="input .eac3 file, or - for stdin")
    wrap.add_argument("output", help="output burst stream, or - for stdout")
    wrap.set_defaults(handler=_command_wrap)

    unwrap = subparsers.add_parser(
        "unwrap", help="validate and extract E-AC-3 from IEC 61937 bursts"
    )
    unwrap.add_argument("input", help="input burst stream, or - for stdin")
    unwrap.add_argument("output", help="output .eac3 file, or - for stdout")
    unwrap.set_defaults(handler=_command_unwrap)

    inspect = subparsers.add_parser("inspect", help="print validated stream metadata")
    inspect.add_argument("kind", choices=("eac3", "burst"))
    inspect.add_argument("input", help="input file, or - for stdin")
    inspect.set_defaults(handler=_command_inspect)

    return parser


def main(argv: Iterable[str] | None = None) -> int:
    parser = _argument_parser()
    args = parser.parse_args(argv)
    try:
        args.handler(args)
    except (FormatError, OSError) as exc:
        parser.exit(2, f"error: {exc}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
