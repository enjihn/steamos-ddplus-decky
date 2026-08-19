#!/usr/bin/env python3
"""Prove the private DD+ 7.1 FFmpeg ABI coexists with stock FFmpeg.

This is deliberately a loader-only test.  It never calls the ALSA plugin's
open function and therefore never touches PCM hardware.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import NoReturn


PRIVATE_SUFFIX = "-steamos-eac3-7_1"
PRIVATE_REQUIRED = {
    "libavcodec": re.compile(r"^libavcodec-steamos-eac3-7_1\.so(?:\.|$)"),
    "libavutil": re.compile(r"^libavutil-steamos-eac3-7_1\.so(?:\.|$)"),
}
STOCK_REQUIRED = {
    "libavcodec": re.compile(r"^libavcodec\.so\.61(?:\.|$)"),
    "libavutil": re.compile(r"^libavutil\.so\.59(?:\.|$)"),
}
PRIVATE_VERSIONS = {
    "avcodec_find_encoder": "LIBAVCODEC_STEAMOS_EAC3_7_1_62",
    "av_opt_set_int": "LIBAVUTIL_STEAMOS_EAC3_7_1_60",
}
STOCK_VERSIONS = {
    "avcodec_find_encoder": "LIBAVCODEC_61",
    "av_opt_set_int": "LIBAVUTIL_59",
}
RTLD_DI_LINKMAP = 2
RELEVANT_MAPPING_PREFIXES = (
    "libasound_module_pcm_steamos_eac3_71.so",
    "libavcodec",
    "libavdevice",
    "libavfilter",
    "libavformat",
    "libavutil",
    "libswresample",
    "libswscale",
)


class LinkMap(ctypes.Structure):
    _fields_ = [
        ("l_addr", ctypes.c_void_p),
        ("l_name", ctypes.c_char_p),
        ("l_ld", ctypes.c_void_p),
        ("l_next", ctypes.c_void_p),
        ("l_prev", ctypes.c_void_p),
    ]


class DlInfo(ctypes.Structure):
    _fields_ = [
        ("dli_fname", ctypes.c_char_p),
        ("dli_fbase", ctypes.c_void_p),
        ("dli_sname", ctypes.c_char_p),
        ("dli_saddr", ctypes.c_void_p),
    ]


class CoexistenceFailure(RuntimeError):
    pass


def fail(message: str) -> NoReturn:
    raise CoexistenceFailure(message)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plugin", required=True, type=Path)
    parser.add_argument("--private-lib-dir", required=True, type=Path)
    return parser.parse_args()


def mapped_files() -> set[Path]:
    maps = Path("/proc/self/maps")
    if not maps.is_file():
        fail("/proc/self/maps is unavailable; refusing to infer loader coexistence")

    result: set[Path] = set()
    for line_number, line in enumerate(
        maps.read_text(encoding="utf-8", errors="strict").splitlines(), start=1
    ):
        fields = line.split(maxsplit=5)
        if len(fields) < 6 or not fields[5].startswith("/"):
            continue
        raw_path = fields[5]
        if raw_path.endswith(" (deleted)"):
            fail(f"mapped file was deleted while loaded (maps line {line_number}): {raw_path}")
        path = Path(raw_path)
        # Rosetta-backed Lima guests may expose unrelated emulator mappings
        # under /mnt/lima-rosetta even though that host-injected mount is not
        # visible inside the container.  Only FFmpeg and this plugin are part
        # of the coexistence proof; require those relevant mappings to remain
        # present and resolvable, while ignoring unrelated loader machinery.
        if not path.name.startswith(RELEVANT_MAPPING_PREFIXES):
            continue
        try:
            result.add(path.resolve(strict=True))
        except OSError as error:
            fail(
                "relevant mapped file cannot be resolved "
                f"(maps line {line_number}): {raw_path}: {error}"
            )
    return result


def is_within(path: Path, directory: Path) -> bool:
    try:
        path.relative_to(directory)
    except ValueError:
        return False
    return True


def matching_mappings(paths: set[Path], pattern: re.Pattern[str]) -> list[Path]:
    return sorted(path for path in paths if pattern.match(path.name))


def load_global(soname: str) -> ctypes.CDLL:
    try:
        return ctypes.CDLL(soname, mode=os.RTLD_NOW | ctypes.RTLD_GLOBAL)
    except OSError as error:
        fail(f"could not preload stock {soname} with RTLD_GLOBAL|RTLD_NOW: {error}")


def readelf(*arguments: str | Path) -> str:
    try:
        result = subprocess.run(
            ["readelf", *map(str, arguments)],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        fail(f"readelf failed: {error}")
    return result.stdout


def relocation_offsets(plugin: Path) -> dict[str, int]:
    output = readelf("-rW", plugin)
    offsets: dict[str, int] = {}
    for line in output.splitlines():
        fields = line.split()
        if len(fields) < 5 or not re.fullmatch(r"[0-9a-fA-F]+", fields[0]):
            continue
        if fields[2] not in ("R_X86_64_JUMP_SLOT", "R_X86_64_GLOB_DAT"):
            continue
        versioned_symbol = fields[4]
        for symbol, version in PRIVATE_VERSIONS.items():
            if versioned_symbol == f"{symbol}@{version}":
                if symbol in offsets:
                    fail(f"plugin has duplicate dynamic relocations for {symbol}")
                offsets[symbol] = int(fields[0], 16)
    missing = sorted(set(PRIVATE_VERSIONS) - set(offsets))
    if missing:
        fail(
            "plugin lacks private-versioned dynamic relocations for: "
            + ", ".join(missing)
        )
    return offsets


def link_map_base(libdl: ctypes.CDLL, handle: ctypes.CDLL) -> int:
    mapping = ctypes.POINTER(LinkMap)()
    if libdl.dlinfo(
        ctypes.c_void_p(handle._handle),
        RTLD_DI_LINKMAP,
        ctypes.byref(mapping),
    ) != 0 or not mapping:
        fail("dlinfo(RTLD_DI_LINKMAP) failed for the loaded plugin")
    base = mapping.contents.l_addr
    if base is None:
        fail("loaded plugin has no link-map base address")
    return int(base)


def provider_for_address(libdl: ctypes.CDLL, address: int) -> Path:
    info = DlInfo()
    if not address or libdl.dladdr(ctypes.c_void_p(address), ctypes.byref(info)) == 0:
        fail(f"dladdr could not identify resolved address 0x{address:x}")
    if not info.dli_fname:
        fail(f"dladdr returned no provider path for address 0x{address:x}")
    return Path(os.fsdecode(info.dli_fname)).resolve(strict=True)


def main() -> int:
    args = parse_args()
    if sys.platform != "linux":
        fail(f"loader coexistence test requires Linux, got {sys.platform!r}")

    plugin = args.plugin.resolve(strict=True)
    private_dir = args.private_lib_dir.resolve(strict=True)
    if not plugin.is_file():
        fail(f"plugin is not a regular file: {plugin}")
    if not private_dir.is_dir():
        fail(f"private FFmpeg directory is not a directory: {private_dir}")
    if is_within(plugin, private_dir):
        fail(f"plugin unexpectedly resides inside private FFmpeg directory: {plugin}")

    # Retain handles for the lifetime of the process.  The order is the property
    # under test: SteamOS may already have loaded these stock libraries globally.
    stock_handles = [
        load_global("libavcodec.so.61"),
        load_global("libavutil.so.59"),
    ]
    before_plugin = mapped_files()
    for family, pattern in STOCK_REQUIRED.items():
        matches = matching_mappings(before_plugin, pattern)
        if not matches:
            fail(
                f"stock {family} was not mapped after its global preload; "
                f"expected basename matching {pattern.pattern}"
            )
        unexpected = [path for path in matches if PRIVATE_SUFFIX in path.name]
        if unexpected:
            fail(f"stock {family} check matched suffixed private libraries: {unexpected}")
        private_stock = [path for path in matches if is_within(path, private_dir)]
        if private_stock:
            fail(f"stock {family} unexpectedly resolved inside {private_dir}: {private_stock}")

    try:
        plugin_handle = ctypes.CDLL(str(plugin), mode=os.RTLD_NOW | ctypes.RTLD_LOCAL)
    except OSError as error:
        fail(f"could not dlopen 7.1 ALSA plugin with RTLD_NOW: {error}")
    try:
        symbol = getattr(plugin_handle, "_snd_pcm_steamos_eac3_7_1_open")
    except AttributeError as error:
        fail(f"7.1 ALSA plugin does not export its required open symbol: {error}")
    if ctypes.cast(symbol, ctypes.c_void_p).value in (None, 0):
        fail("7.1 ALSA plugin open symbol resolved to a null address")

    version_info = readelf("--version-info", plugin)
    for version in PRIVATE_VERSIONS.values():
        if version not in version_info:
            fail(f"plugin does not require private symbol version {version}")
    for version in STOCK_VERSIONS.values():
        if re.search(rf"\b{re.escape(version)}\b", version_info):
            fail(f"plugin still requires stock FFmpeg symbol version {version}")

    libdl_name = ctypes.util.find_library("dl")
    libdl = ctypes.CDLL(libdl_name or None)
    libdl.dlinfo.argtypes = [
        ctypes.c_void_p,
        ctypes.c_int,
        ctypes.POINTER(ctypes.POINTER(LinkMap)),
    ]
    libdl.dlinfo.restype = ctypes.c_int
    libdl.dladdr.argtypes = [ctypes.c_void_p, ctypes.POINTER(DlInfo)]
    libdl.dladdr.restype = ctypes.c_int
    libdl.dlvsym.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
    libdl.dlvsym.restype = ctypes.c_void_p

    base = link_map_base(libdl, plugin_handle)
    offsets = relocation_offsets(plugin)
    resolved_providers: dict[str, Path] = {}
    for symbol_name, offset in offsets.items():
        resolved = ctypes.c_void_p.from_address(base + offset).value
        if not resolved:
            fail(f"RTLD_NOW left the {symbol_name} relocation unresolved")
        provider = provider_for_address(libdl, int(resolved))
        if not is_within(provider, private_dir):
            fail(f"plugin relocation {symbol_name} resolved outside private runtime: {provider}")
        stock_handle = stock_handles[0] if symbol_name.startswith("avcodec_") else stock_handles[1]
        stock_address = libdl.dlvsym(
            ctypes.c_void_p(stock_handle._handle),
            symbol_name.encode(),
            STOCK_VERSIONS[symbol_name].encode(),
        )
        if not stock_address:
            fail(f"stock preload lacks {symbol_name}@{STOCK_VERSIONS[symbol_name]}")
        stock_provider = provider_for_address(libdl, int(stock_address))
        if is_within(stock_provider, private_dir):
            fail(f"stock {symbol_name} unexpectedly resolved inside private runtime")
        if int(stock_address) == int(resolved):
            fail(f"plugin relocation {symbol_name} interposed onto stock FFmpeg")
        resolved_providers[symbol_name] = provider

    after_plugin = mapped_files()
    if plugin not in after_plugin:
        fail(f"dlopen returned successfully but the plugin is absent from /proc/self/maps: {plugin}")

    for family, pattern in STOCK_REQUIRED.items():
        matches = matching_mappings(after_plugin, pattern)
        if not matches:
            fail(f"stock {family} disappeared after loading the private plugin")

    for family, pattern in PRIVATE_REQUIRED.items():
        matches = matching_mappings(after_plugin, pattern)
        if not matches:
            fail(
                f"private {family} was not mapped with the 7.1 plugin; "
                f"expected basename matching {pattern.pattern}"
            )
        escaped = [path for path in matches if not is_within(path, private_dir)]
        if escaped:
            fail(f"private {family} mappings escaped {private_dir}: {escaped}")

    all_private_ffmpeg = sorted(
        path
        for path in after_plugin
        if PRIVATE_SUFFIX in path.name and path.name.startswith(("libav", "libsw"))
    )
    if not all_private_ffmpeg:
        fail("no suffixed private FFmpeg libraries were present in /proc/self/maps")
    escaped_private = [
        path for path in all_private_ffmpeg if not is_within(path, private_dir)
    ]
    if escaped_private:
        fail(f"suffixed private FFmpeg mappings escaped {private_dir}: {escaped_private}")

    # Keep these references live through the final maps checks.
    assert stock_handles and plugin_handle
    print("DD+ 7.1 loader coexistence: PASS")
    print("stock mappings:")
    for family, pattern in STOCK_REQUIRED.items():
        print(f"  {family}: {', '.join(map(str, matching_mappings(after_plugin, pattern)))}")
    print("private mappings:")
    for path in all_private_ffmpeg:
        print(f"  {path}")
    print("private relocation providers:")
    for symbol_name, provider in sorted(resolved_providers.items()):
        print(f"  {symbol_name}: {provider}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (CoexistenceFailure, OSError, UnicodeError) as error:
        print(f"DD+ 7.1 loader coexistence: FAIL: {error}", file=sys.stderr)
        raise SystemExit(1)
