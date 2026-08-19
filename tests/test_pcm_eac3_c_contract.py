#!/usr/bin/env python3
"""Compile and exercise pcm_eac3.c's exported test seams when deps exist."""

from __future__ import annotations

import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


COMPONENT_DIR = Path(__file__).resolve().parents[1]
TOOLS_DIR = COMPONENT_DIR / "tools"
sys.path.insert(0, str(TOOLS_DIR))

import eac3_iec61937 as burst  # noqa: E402
from test_eac3_iec61937 import make_eac3_frame  # noqa: E402


class ProductionCContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tempdir = tempfile.TemporaryDirectory(
            prefix="steamos-eac3-c-contract-"
        )
        cls.binary = Path(cls.tempdir.name) / "pcm-eac3-contract"

        cc = os.environ.get("CC") or shutil.which("cc")
        pkg_config = os.environ.get("PKG_CONFIG") or shutil.which("pkg-config")
        if not cc or not pkg_config:
            cls.tempdir.cleanup()
            raise unittest.SkipTest("C compiler or pkg-config is unavailable")

        packages = ("alsa", "libavcodec", "libavutil")
        probe = subprocess.run(
            [pkg_config, "--exists", *packages],
            check=False,
        )
        if probe.returncode:
            cls.tempdir.cleanup()
            raise unittest.SkipTest(
                "ALSA and FFmpeg development packages are unavailable"
            )
        flags = subprocess.run(
            [pkg_config, "--cflags", "--libs", *packages],
            check=True,
            stdout=subprocess.PIPE,
            text=True,
        ).stdout
        command = [
            cc,
            "-std=gnu11",
            "-O1",
            "-g",
            "-DPIC",
            "-fPIC",
            "-Wall",
            "-Wextra",
            "-Werror",
            # FFmpeg 7.1.1 marks codec->sample_fmts deprecated, while the
            # pinned production source deliberately retains that compatible
            # lookup for now. Keep every other compiler warning fatal.
            "-Wno-error=deprecated-declarations",
            "-I",
            str(COMPONENT_DIR / "plugin"),
            str(COMPONENT_DIR / "tests" / "pcm_eac3_contract.c"),
            str(COMPONENT_DIR / "plugin" / "pcm_eac3.c"),
            *shlex.split(flags),
            "-o",
            str(cls.binary),
        ]
        compiled = subprocess.run(
            command,
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        if compiled.returncode:
            cls.tempdir.cleanup()
            raise AssertionError(
                "could not compile production C contract test:\n"
                + compiled.stdout
                + compiled.stderr
            )

    @classmethod
    def tearDownClass(cls) -> None:
        if hasattr(cls, "tempdir"):
            cls.tempdir.cleanup()

    def test_production_self_test_vectors(self) -> None:
        result = subprocess.run(
            [str(self.binary)],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertEqual(
            result.returncode, 0, result.stdout + result.stderr
        )
        self.assertIn("contract tests passed", result.stdout)

    def test_production_packer_matches_independent_oracle(self) -> None:
        frame = make_eac3_frame(size=2_560, seed=109)
        result = subprocess.run(
            [str(self.binary), "pack"],
            input=frame,
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.assertEqual(
            result.returncode,
            0,
            result.stderr.decode("utf-8", errors="replace"),
        )
        self.assertEqual(result.stdout, burst.pack_eac3_frames([frame]))


if __name__ == "__main__":
    unittest.main()
