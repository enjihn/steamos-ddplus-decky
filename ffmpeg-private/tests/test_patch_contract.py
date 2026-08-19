#!/usr/bin/env python3
from __future__ import annotations

import hashlib
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


def load_lock() -> dict[str, str]:
    values: dict[str, str] = {}
    for line in (ROOT / "sources.lock").read_text().splitlines():
        if line and not line.startswith("#"):
            key, value = line.split("=", 1)
            values[key] = value
    return values


lock = load_lock()
patch_path = ROOT / "patches" / "0002-dependent-substream-corrections.patch"
isolation_path = ROOT / "patches" / "0003-private-symbol-version-namespace.patch"
upstream_path = ROOT / "patches" / "0001-upstream-pr-21668.patch"
patch_bytes = patch_path.read_bytes()
patch_text = patch_bytes.decode()
isolation_bytes = isolation_path.read_bytes()
isolation_text = isolation_bytes.decode()

assert hashlib.sha256(patch_bytes).hexdigest() == lock["CORRECTION_PATCH_SHA256"]
assert hashlib.sha256(isolation_bytes).hexdigest() == lock["ISOLATION_PATCH_SHA256"]
assert len(upstream_path.read_bytes()) == 18_924
assert hashlib.sha256(upstream_path.read_bytes()).hexdigest() == lock["DEPENDENT_PR_PATCH_SHA256"]
assert upstream_path.read_text().startswith(f"From {lock['DEPENDENT_PR_HEAD']} ")
assert lock["FFMPEG_PARENT_COMMIT"] == "8518599cd135ce3cbad903197e9573ed48fbd9fb"
assert lock["DEPENDENT_PR_HEAD"] == "92cf6e8cf4a00ae9c63ab13a05f773c1a71611c7"
assert lock["DEPENDENT_PR_PATCH_SHA256"] == (
    "ec6f85bc87734ff20c60af537371fe8cbd89deadf62e2215d433f2b878e77852"
)
assert lock["CORRECTION_TREE"] == "60b514fc33f88185e6dae66b0f7115bd103a196f"
assert lock["CORRECTED_TREE"] == "d604f38ac50f82456829473174f11fce8414d457"
for required in (
    "frame_bits += 1 + 8 + 1 + 16",
    "!s->options.dependent_substream && s->num_blocks != 6",
    "!s->eac3 || !s->options.dependent_substream",
    "else if (!s->options.dependent_substream)",
    "!opt->dependent_substream && opt->eac3_mixing_metadata",
    "!opt->dependent_substream && opt->eac3_info_metadata",
    "AV_CH_SIDE_LEFT",
    "AV_CH_SIDE_RIGHT",
    "0x1A00",
    "allow_per_frame_metadata",
):
    assert required in patch_text, required

for library in (
    "LIBAVCODEC",
    "LIBAVDEVICE",
    "LIBAVFILTER",
    "LIBAVFORMAT",
    "LIBAVUTIL",
    "LIBSWRESAMPLE",
    "LIBSWSCALE",
):
    assert f"-{library}_MAJOR" in isolation_text
    assert f"+{library}_STEAMOS_EAC3_7_1_MAJOR" in isolation_text

print("patch locks, correction, and symbol-isolation contracts: PASS")
