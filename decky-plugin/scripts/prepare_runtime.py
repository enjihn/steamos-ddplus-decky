#!/usr/bin/env python3
"""Extract the accepted DD+ runtime into a Decky release payload."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import tarfile
import tempfile
from pathlib import Path, PurePosixPath


ACCEPTED_RUNTIME_SHA256 = "a1e0ff978d2a1b214bd9949a188ac68cf9bda3d7e4ada58768fad1a2e1b1ae32"
ACCEPTED_SOURCE_SHA256 = "ef021f680442d30b5e9c78edac839f845152e34bebf7d00e0c915da9f8feb351"
ACCEPTED_PLUGIN_SHA256 = "4c2d1fecbc87a8000d34006f4c562ca0eba5356adcafae7e97f81cd75cf730a4"
RUNTIME_FILES = (
    "bin/pcm-eac3-71-selftest",
    "lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so",
    "lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62.30.100",
    "lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so.60.30.100",
    "BUILD_PROVENANCE.env",
    "FFMPEG_BUILD_CONFIGURATION.txt",
    "FFMPEG-CHANGES.md",
    "FFMPEG-NOTICE.md",
    "FFMPEG_CHANGES.diff",
    "COPYING.LGPL-2.1",
    "THIRD_PARTY_NOTICES.md",
)
RUNTIME_LINKS = (
    "lib/private-ffmpeg/libavcodec-steamos-eac3-7_1.so.62",
    "lib/private-ffmpeg/libavutil-steamos-eac3-7_1.so.60",
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def safe_member(member: tarfile.TarInfo, root: str) -> None:
    path = PurePosixPath(member.name)
    if path.is_absolute() or not path.parts or path.parts[0] != root:
        raise SystemExit(f"unsafe archive member: {member.name}")
    if any(part in {"", ".", ".."} for part in path.parts):
        raise SystemExit(f"unsafe archive member: {member.name}")
    if not (member.isdir() or member.isreg() or member.issym()):
        raise SystemExit(f"unsupported archive member type: {member.name}")
    if member.issym():
        target = PurePosixPath(member.linkname)
        if target.is_absolute() or ".." in target.parts:
            raise SystemExit(f"unsafe archive symlink: {member.name}")


def extract_verified(archive_path: Path, destination: Path) -> Path:
    with tarfile.open(archive_path, "r:gz") as archive:
        members = archive.getmembers()
        roots = {PurePosixPath(item.name).parts[0] for item in members if item.name}
        if len(roots) != 1:
            raise SystemExit("runtime archive must have one top-level directory")
        root = next(iter(roots))
        names: set[str] = set()
        symlinks: set[str] = set()
        for member in members:
            safe_member(member, root)
            if member.name in names:
                raise SystemExit(f"duplicate archive member: {member.name}")
            names.add(member.name)
            if member.issym():
                symlinks.add(member.name)
        for name in names:
            parts = PurePosixPath(name).parts
            for index in range(1, len(parts)):
                if str(PurePosixPath(*parts[:index])) in symlinks:
                    raise SystemExit(f"archive member descends through symlink: {name}")

        for member in sorted(members, key=lambda item: (len(PurePosixPath(item.name).parts), item.name)):
            relative = PurePosixPath(member.name)
            target = destination.joinpath(*relative.parts)
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif member.isreg():
                target.parent.mkdir(parents=True, exist_ok=True)
                source = archive.extractfile(member)
                if source is None:
                    raise SystemExit(f"cannot read archive member: {member.name}")
                with source, target.open("xb") as output:
                    shutil.copyfileobj(source, output)
                target.chmod(0o755 if member.mode & 0o111 else 0o644)
        for member in sorted((item for item in members if item.issym()), key=lambda item: item.name):
            target = destination.joinpath(*PurePosixPath(member.name).parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.symlink_to(member.linkname)
        return destination / root


def parse_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        key, separator, value = raw.partition("=")
        if not separator or not key or key in values:
            raise SystemExit(f"invalid manifest line: {raw}")
        values[key] = value
    return values


def verify_package(root: Path) -> dict[str, str]:
    expected: dict[str, str] = {}
    for raw in (root / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
        digest, separator, relative = raw.partition("  ./")
        if not separator or len(digest) != 64:
            raise SystemExit(f"malformed SHA256SUMS line: {raw}")
        expected[relative] = digest
    for relative, digest in expected.items():
        path = root / relative
        if not path.is_file() or path.is_symlink() or sha256(path) != digest:
            raise SystemExit(f"runtime package checksum failed: {relative}")
    manifest = parse_env(root / "manifest.env")
    if manifest.get("PLUGIN_SHA256") != ACCEPTED_PLUGIN_SHA256:
        raise SystemExit("runtime package is not the accepted DD+ plugin")
    if manifest.get("CORRESPONDING_SOURCE_SHA256") != ACCEPTED_SOURCE_SHA256:
        raise SystemExit("runtime package references the wrong corresponding source")
    return manifest


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime-archive", type=Path, required=True)
    parser.add_argument("--source-archive", type=Path, required=True)
    parser.add_argument("--plugin-dir", type=Path, required=True)
    args = parser.parse_args()
    runtime_archive = args.runtime_archive.resolve(strict=True)
    source_archive = args.source_archive.resolve(strict=True)
    plugin_dir = args.plugin_dir.resolve(strict=True)
    if sha256(runtime_archive) != ACCEPTED_RUNTIME_SHA256:
        raise SystemExit("runtime archive is not the accepted r2 artifact")
    if sha256(source_archive) != ACCEPTED_SOURCE_SHA256:
        raise SystemExit("corresponding source archive checksum mismatch")

    payload = plugin_dir / "payload"
    runtime_output = payload / "runtime"
    if payload.parent != plugin_dir or runtime_output.parent != payload:
        raise SystemExit("unsafe payload destination")
    payload.mkdir(parents=True, exist_ok=True)
    if runtime_output.exists():
        shutil.rmtree(runtime_output)
    runtime_output.mkdir()

    with tempfile.TemporaryDirectory(prefix="steamos-ddplus-runtime.") as temporary:
        package_root = extract_verified(runtime_archive, Path(temporary))
        manifest = verify_package(package_root)
        for relative in RUNTIME_FILES:
            source = package_root / relative
            if not source.is_file() or source.is_symlink():
                raise SystemExit(f"required runtime file is missing: {relative}")
            destination = runtime_output / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, destination)
        for relative in RUNTIME_LINKS:
            source = package_root / relative
            if not source.is_symlink():
                raise SystemExit(f"required runtime link is missing: {relative}")
            destination = runtime_output / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            # Decky ZIP extraction does not promise POSIX symlink restoration.
            # Materialize the SONAME aliases as identical regular files so the
            # private loader closure remains self-contained after installation.
            shutil.copy2(source.resolve(), destination)

    files = {
        path.relative_to(runtime_output).as_posix(): sha256(path)
        for path in sorted(runtime_output.rglob("*"))
        if path.is_file() and not path.is_symlink()
    }
    links = {
        path.relative_to(runtime_output).as_posix(): os.readlink(path)
        for path in sorted(runtime_output.rglob("*"))
        if path.is_symlink()
    }
    payload_manifest = {
        "schema": 1,
        "runtime_version": manifest["RELEASE_VERSION"],
        "accepted_plugin_sha256": ACCEPTED_PLUGIN_SHA256,
        "corresponding_source_archive": source_archive.name,
        "corresponding_source_sha256": ACCEPTED_SOURCE_SHA256,
        "files": files,
        "symlinks": links,
    }
    (payload / "runtime-manifest.json").write_text(
        json.dumps(payload_manifest, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


if __name__ == "__main__":
    main()
