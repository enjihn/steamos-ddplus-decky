#!/usr/bin/env python3
"""Create a deterministic Decky ZIP from a validated build tree."""

from __future__ import annotations

import argparse
import hashlib
import json
import stat
import zipfile
from pathlib import Path


ZIP_TIME = (2026, 8, 19, 0, 0, 0)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def add_file(archive: zipfile.ZipFile, source: Path, target: str, executable: bool = False) -> None:
    info = zipfile.ZipInfo(target, ZIP_TIME)
    info.compress_type = zipfile.ZIP_DEFLATED
    mode = 0o755 if executable else 0o644
    info.external_attr = (stat.S_IFREG | mode) << 16
    archive.writestr(info, source.read_bytes())


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo-root", type=Path, required=True)
    parser.add_argument("--source-archive", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    root = args.repo_root.resolve(strict=True)
    plugin = root / "decky-plugin"
    source_archive = args.source_archive.resolve(strict=True)
    output = args.output_dir.resolve()
    output.mkdir(parents=True, exist_ok=True)
    version = json.loads((plugin / "package.json").read_text(encoding="utf-8"))["version"]
    zip_path = output / f"steamos-ddplus-decky-{version}.zip"
    if zip_path.exists():
        zip_path.unlink()

    required = [
        plugin / "dist/index.js",
        plugin / "main.py",
        plugin / "plugin.json",
        plugin / "package.json",
        plugin / "README.md",
        plugin / "LICENSE",
        plugin / "payload/runtime-manifest.json",
    ]
    for path in required:
        if not path.is_file():
            raise SystemExit(f"required Decky release file is missing: {path}")

    with zipfile.ZipFile(zip_path, "w") as archive:
        for relative in ("dist/index.js", "main.py", "plugin.json", "package.json", "README.md", "LICENSE"):
            add_file(archive, plugin / relative, f"steamos-ddplus/{relative}")
        add_file(archive, root / "COPYING.LGPL-2.1", "steamos-ddplus/COPYING.LGPL-2.1")
        add_file(archive, root / "THIRD_PARTY_NOTICES.md", "steamos-ddplus/THIRD_PARTY_NOTICES.md")
        for base in (plugin / "py_modules", plugin / "payload"):
            for path in sorted(base.rglob("*")):
                if path.is_dir():
                    continue
                relative = path.relative_to(plugin).as_posix()
                if path.is_symlink():
                    # ZIP symlink semantics are inconsistent across Decky extractors;
                    # store the linked DSO bytes as a regular file instead.
                    add_file(archive, path.resolve(), f"steamos-ddplus/{relative}")
                else:
                    executable = relative.endswith("pcm-eac3-71-selftest")
                    add_file(archive, path, f"steamos-ddplus/{relative}", executable)

    source_copy = output / source_archive.name
    if source_copy.resolve() != source_archive:
        source_copy.write_bytes(source_archive.read_bytes())
    sums = {
        zip_path.name: sha256(zip_path),
        source_copy.name: sha256(source_copy),
    }
    (output / "SHA256SUMS").write_text(
        "".join(f"{digest}  {name}\n" for name, digest in sorted(sums.items())),
        encoding="utf-8",
    )


if __name__ == "__main__":
    main()
