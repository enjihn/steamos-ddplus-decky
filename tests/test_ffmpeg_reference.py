#!/usr/bin/env python3
"""Optional byte-for-byte comparison with FFmpeg's IEC 61937 muxer."""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import sys
import unittest
from pathlib import Path


TOOLS_DIR = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS_DIR))

import eac3_iec61937 as burst  # noqa: E402


def _run(command: list[str], input_bytes: bytes = b"") -> subprocess.CompletedProcess:
    return subprocess.run(
        command,
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=30,
    )


class FfmpegReferenceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        requested = os.environ.get("FFMPEG")
        cls.ffmpeg = requested or shutil.which("ffmpeg")
        if not cls.ffmpeg:
            raise unittest.SkipTest(
                "ffmpeg is not installed; set FFMPEG to a 7.1.1 binary"
            )

        version = _run([cls.ffmpeg, "-version"])
        if version.returncode:
            raise unittest.SkipTest("ffmpeg -version failed")
        cls.version_line = version.stdout.decode(
            "utf-8", errors="replace"
        ).splitlines()[0]
        if os.environ.get("REQUIRE_FFMPEG_7_1_1") == "1":
            if "7.1.1" not in cls.version_line:
                raise AssertionError(
                    "REQUIRE_FFMPEG_7_1_1=1 but selected binary is "
                    + cls.version_line
                )

        encoders = _run([cls.ffmpeg, "-hide_banner", "-encoders"])
        muxers = _run([cls.ffmpeg, "-hide_banner", "-muxers"])
        if b" eac3 " not in encoders.stdout:
            raise unittest.SkipTest("selected ffmpeg lacks the E-AC-3 encoder")
        if b" spdif " not in muxers.stdout:
            raise unittest.SkipTest("selected ffmpeg lacks the spdif muxer")

    def encode_reference_frames(self) -> bytes:
        result = _run(
            [
                self.ffmpeg,
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "anullsrc=channel_layout=5.1:sample_rate=48000",
                "-frames:a",
                "4",
                "-c:a",
                "eac3",
                "-b:a",
                "768k",
                "-f",
                "eac3",
                "pipe:1",
            ]
        )
        self.assertEqual(
            result.returncode,
            0,
            result.stderr.decode("utf-8", errors="replace"),
        )
        self.assertTrue(result.stdout, "ffmpeg produced no E-AC-3 bytes")
        frames = burst.split_eac3_stream(result.stdout)
        self.assertEqual(len(frames), 4)
        self.assertEqual(
            {len(frame) for frame in frames},
            {3_072},
            "768-kbps, 32-ms E-AC-3 frames must be exactly 3,072 bytes",
        )
        return result.stdout

    def ffmpeg_spdif(self, elementary: bytes) -> bytes:
        result = _run(
            [
                self.ffmpeg,
                "-v",
                "error",
                "-f",
                "eac3",
                "-i",
                "pipe:0",
                "-map",
                "0:a:0",
                "-c:a",
                "copy",
                "-f",
                "spdif",
                "pipe:1",
            ],
            elementary,
        )
        self.assertEqual(
            result.returncode,
            0,
            result.stderr.decode("utf-8", errors="replace"),
        )
        return result.stdout

    def decode_eac3(self, elementary: bytes) -> bytes:
        result = _run(
            [
                self.ffmpeg,
                "-v",
                "error",
                "-f",
                "eac3",
                "-i",
                "pipe:0",
                "-map",
                "0:a:0",
                "-f",
                "s16le",
                "-acodec",
                "pcm_s16le",
                "pipe:1",
            ],
            elementary,
        )
        self.assertEqual(
            result.returncode,
            0,
            result.stderr.decode("utf-8", errors="replace"),
        )
        self.assertTrue(result.stdout, "ffmpeg decoded no PCM samples")
        return result.stdout

    def test_matches_ffmpeg_spdif_muxer_byte_for_byte(self) -> None:
        elementary = self.encode_reference_frames()
        expected = self.ffmpeg_spdif(elementary)
        actual = burst.pack_eac3_stream(elementary)
        self.assertEqual(len(expected) % burst.EAC3_BURST_BYTES, 0)
        self.assertEqual(actual[:8], bytes.fromhex("72 f8 1f 4e 15 00 00 0c"))
        self.assertEqual(
            actual,
            expected,
            "oracle differs from " + self.version_line,
        )

    def test_extract_and_decode_round_trip(self) -> None:
        elementary = self.encode_reference_frames()
        wrapped = burst.pack_eac3_stream(elementary)
        extracted = b"".join(
            burst.unpack_iec61937_eac3_burst(item).payload
            for item in burst.split_iec61937_bursts(wrapped)
        )
        self.assertEqual(
            hashlib.sha256(extracted).digest(),
            hashlib.sha256(elementary).digest(),
        )
        self.assertEqual(
            self.decode_eac3(extracted),
            self.decode_eac3(elementary),
        )


if __name__ == "__main__":
    unittest.main()
