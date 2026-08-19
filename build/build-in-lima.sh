#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
project_root="$(cd -- "${script_dir}/.." && pwd -P)"
lima_instance="${ENHANCED_HDMI_LIMA_INSTANCE:-steam-autohdr-amd64}"
builder_image='localhost/steamos-eac3-builder:ffmpeg-7.1.1'
build_mode=${1:-legacy}
guest_home=''
guest_stage=''
local_71_transfer=''

case "$build_mode" in
    legacy|--7.1) ;;
    *)
        printf 'usage: %s [--7.1]\n' "$0" >&2
        exit 2
        ;;
esac

if [[ ! "${lima_instance}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    printf 'Unsafe Lima instance name: %s\n' "${lima_instance}" >&2
    exit 1
fi

limactl start "${lima_instance}" >/dev/null
guest_home="$(
    limactl shell "${lima_instance}" -- sh -lc \
        'test -n "${HOME:-}" && cd -- "${HOME}" && pwd -P'
)"
if [[ ! "${guest_home}" =~ ^/[A-Za-z0-9._/-]+$ || "${guest_home}" == / ]]; then
    printf 'Unsafe Lima guest home: %s\n' "${guest_home}" >&2
    exit 1
fi

guest_stage="$(
    limactl shell "${lima_instance}" -- \
        mktemp -d "${guest_home}/steamos-eac3-build.XXXXXX"
)"
case "${guest_stage}" in
    "${guest_home}"/steamos-eac3-build.*) ;;
    *)
        printf 'Unexpected Lima staging directory: %s\n' "${guest_stage}" >&2
        exit 1
        ;;
esac

cleanup() {
    limactl shell "${lima_instance}" -- \
        find "${guest_stage}" -depth -delete >/dev/null 2>&1 || true
    if [[ -n ${local_71_transfer:-} &&
          $local_71_transfer == "${project_root}/.build/eac3-71-transfer."* &&
          -d $local_71_transfer ]]; then
        find "$local_71_transfer" -depth -delete
    fi
}
trap cleanup EXIT

limactl shell "${lima_instance}" -- mkdir "${guest_stage}/repo"
limactl copy --backend=scp --recursive \
    "${project_root}/build" \
    "${project_root}/deploy" \
    "${project_root}/plugin" \
    "${project_root}/tests" \
    "${project_root}/tools" \
    "${lima_instance}:${guest_stage}/repo/"

if [[ $build_mode == --7.1 ]]; then
    limactl shell "${lima_instance}" -- \
        mkdir "${guest_stage}/repo/ffmpeg-private"
    limactl copy --backend=scp \
        "${project_root}/ffmpeg-private/README.md" \
        "${project_root}/ffmpeg-private/audit-elf.sh" \
        "${project_root}/ffmpeg-private/build.sh" \
        "${project_root}/ffmpeg-private/configure-flags.sh" \
        "${project_root}/ffmpeg-private/prepare-source.sh" \
        "${project_root}/ffmpeg-private/sources.lock" \
        "${lima_instance}:${guest_stage}/repo/ffmpeg-private/"
    limactl copy --backend=scp --recursive \
        "${project_root}/ffmpeg-private/patches" \
        "${project_root}/ffmpeg-private/tests" \
        "${lima_instance}:${guest_stage}/repo/ffmpeg-private/"
fi

limactl shell "${lima_instance}" -- sh -lc \
    "podman build --platform linux/amd64 --pull=missing \
        --tag '${builder_image}' \
        --file '${guest_stage}/repo/build/Containerfile' \
        '${guest_stage}/repo/build'"

container_build='bash build/build.sh'
if [[ $build_mode == --7.1 ]]; then
    container_build+=' && bash build/build-7.1.sh'
fi
limactl shell "${lima_instance}" -- sh -lc \
    "podman run --rm --platform linux/amd64 \
        --volume '${guest_stage}/repo:/work:Z' \
        --workdir /work \
        '${builder_image}' \
        bash -lc '${container_build}'"

mkdir -p "${project_root}/.build"
if [[ $build_mode == legacy ]]; then
    for artifact in \
        libasound_module_pcm_steamos_eac3.so \
        alsa-longmax-harness \
        SHA256SUMS; do
        limactl copy --backend=scp \
            "${lima_instance}:${guest_stage}/repo/.build/${artifact}" \
            "${project_root}/.build/${artifact}"
    done
    chmod 0644 \
        "${project_root}/.build/libasound_module_pcm_steamos_eac3.so" \
        "${project_root}/.build/SHA256SUMS"
    chmod 0755 "${project_root}/.build/alsa-longmax-harness"
    (
        cd "${project_root}/.build"
        sha256sum --check SHA256SUMS
    )
else
    # The 7.1 build still runs the complete legacy regression inside the
    # disposable guest, but it must not replace the host's accepted 5.1 build
    # artifacts.  The accepted 5.1 release is an independent rollback anchor.
    printf 'Legacy DD+ 5.1 regression passed in the isolated builder; host 5.1 artifacts were preserved.\n'
fi

if [[ $build_mode == --7.1 ]]; then
    # shellcheck source=../ffmpeg-private/sources.lock
    source "${project_root}/ffmpeg-private/sources.lock"
    local_71_parent="${project_root}/.build/eac3-71"
    local_71_output="${local_71_parent}/${CORRECTED_TREE}"
    [[ ! -e $local_71_output ]] || {
        printf 'refusing to overwrite local locked 7.1 output: %s\n' \
            "$local_71_output" >&2
        exit 1
    }
    mkdir -p "$local_71_parent"
    local_71_transfer=$(mktemp -d \
        "${project_root}/.build/eac3-71-transfer.XXXXXX")
    guest_71_tar="${guest_stage}/eac3-71-output.tar"
    local_71_tar="${local_71_transfer}/eac3-71-output.tar"
    limactl shell "${lima_instance}" -- tar \
        -C "${guest_stage}/repo/.build/eac3-71" \
        -cf "$guest_71_tar" "$CORRECTED_TREE"
    limactl copy --backend=scp \
        "${lima_instance}:${guest_71_tar}" \
        "$local_71_tar"
    python3 - "$local_71_tar" "$local_71_transfer" "$CORRECTED_TREE" <<'PY'
import os
from pathlib import Path, PurePosixPath
import posixpath
import shutil
import sys
import tarfile

archive_path, destination_text, expected_root = sys.argv[1:]
destination = Path(destination_text).resolve(strict=True)

with tarfile.open(archive_path, mode="r:") as archive:
    members = archive.getmembers()
    names = set()
    symlinks = set()
    for member in members:
        path = PurePosixPath(member.name)
        if (path.is_absolute() or not path.parts or path.parts[0] != expected_root
                or any(part in ("", ".", "..") for part in path.parts)):
            raise SystemExit(f"unsafe 7.1 transfer member: {member.name!r}")
        if member.name in names:
            raise SystemExit(f"duplicate 7.1 transfer member: {member.name!r}")
        names.add(member.name)
        if member.issym():
            link = PurePosixPath(member.linkname)
            combined = posixpath.normpath(str(path.parent / link))
            combined_path = PurePosixPath(combined)
            if (link.is_absolute() or not combined_path.parts
                    or combined_path.parts[0] != expected_root
                    or ".." in combined_path.parts):
                raise SystemExit(
                    f"unsafe 7.1 transfer symlink: {member.name!r} -> {member.linkname!r}"
                )
            symlinks.add(member.name)
        elif not (member.isdir() or member.isreg()):
            raise SystemExit(
                f"unsupported 7.1 transfer member type: {member.name!r}"
            )

    for name in names:
        parts = PurePosixPath(name).parts
        for index in range(1, len(parts)):
            if str(PurePosixPath(*parts[:index])) in symlinks:
                raise SystemExit(f"7.1 transfer member descends through symlink: {name!r}")

    for member in sorted(members, key=lambda item: (len(PurePosixPath(item.name).parts), item.name)):
        if member.issym():
            continue
        target = destination.joinpath(*PurePosixPath(member.name).parts)
        if member.isdir():
            target.mkdir(mode=0o755, parents=True, exist_ok=True)
            os.chmod(target, 0o755)
            continue
        target.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        source = archive.extractfile(member)
        if source is None:
            raise SystemExit(f"could not read 7.1 transfer member: {member.name!r}")
        with source, target.open("xb") as output:
            shutil.copyfileobj(source, output)
        os.chmod(target, 0o755 if member.mode & 0o111 else 0o644)

    for member in sorted((item for item in members if item.issym()), key=lambda item: item.name):
        target = destination.joinpath(*PurePosixPath(member.name).parts)
        target.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        os.symlink(member.linkname, target)
PY
    transferred_output="${local_71_transfer}/${CORRECTED_TREE}"
    (
        cd "$transferred_output"
        sha256sum --check SHA256SUMS
        find . -type l -print0 | while IFS= read -r -d '' link; do
            printf '%s -> %s\n' "${link#./}" "$(readlink "$link")"
        done | sort >PRIVATE_FFMPEG_LINKS.actual
        cmp PRIVATE_FFMPEG_LINKS PRIVATE_FFMPEG_LINKS.actual >/dev/null
        rm PRIVATE_FFMPEG_LINKS.actual
    )
    mv "$transferred_output" "$local_71_output"
    find "$local_71_transfer" -depth -delete
    local_71_transfer=''
    local_plugin="$local_71_output/lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so"
    if command -v sha256sum >/dev/null 2>&1; then
        plugin_sha=$(sha256sum "$local_plugin" | awk '{print $1}')
    else
        plugin_sha=$(shasum -a 256 "$local_plugin" | awk '{print $1}')
    fi
    release_version=${EAC3_71_RELEASE_VERSION:-"0.2.0-${plugin_sha:0:12}-r2"}
    [[ $release_version =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] || {
        printf 'unsafe DD+ 7.1 release version: %s\n' "$release_version" >&2
        exit 1
    }
    "${script_dir}/package-ffmpeg-source-7.1.sh"
    "${script_dir}/package-release-7.1.sh" "$release_version"
    printf 'Pinned x86_64 paired-substream DD+ 7.1 build completed successfully.\n'
fi

printf 'Pinned x86_64 E-AC-3 regression build completed successfully.\n'
