#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091
source "$ROOT/sources.lock"

SOURCE_DIR=${1:-"$ROOT/.build/source/$CORRECTED_TREE"}
PATCH_FILE="$ROOT/patches/0002-dependent-substream-corrections.patch"
UPSTREAM_PATCH="$ROOT/patches/0001-upstream-pr-21668.patch"
ISOLATION_PATCH="$ROOT/patches/0003-private-symbol-version-namespace.patch"

for tool in git sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "missing required tool: $tool" >&2
        exit 1
    }
done

actual_patch_sha=$(sha256sum "$PATCH_FILE" | awk '{print $1}')
if [[ "$actual_patch_sha" != "$CORRECTION_PATCH_SHA256" ]]; then
    echo "correction patch hash mismatch: $actual_patch_sha" >&2
    exit 1
fi
actual_upstream_sha=$(sha256sum "$UPSTREAM_PATCH" | awk '{print $1}')
if [[ "$actual_upstream_sha" != "$DEPENDENT_PR_PATCH_SHA256" ]]; then
    echo "vendored upstream PR patch hash mismatch: $actual_upstream_sha" >&2
    exit 1
fi
actual_isolation_sha=$(sha256sum "$ISOLATION_PATCH" | awk '{print $1}')
if [[ "$actual_isolation_sha" != "$ISOLATION_PATCH_SHA256" ]]; then
    echo "isolation patch hash mismatch: $actual_isolation_sha" >&2
    exit 1
fi
first_line=$(sed -n '1p' "$UPSTREAM_PATCH")
if [[ "$first_line" != "From $DEPENDENT_PR_HEAD Mon Sep 17 00:00:00 2001" ]]; then
    echo "vendored upstream PR head marker mismatch: $first_line" >&2
    exit 1
fi

if [[ -e "$SOURCE_DIR/.git" ]]; then
    actual_parent=$(git -C "$SOURCE_DIR" rev-parse HEAD)
    actual_tree=$(git -C "$SOURCE_DIR" write-tree)
    untracked=$(git -C "$SOURCE_DIR" ls-files --others --exclude-standard)
    if [[ "$actual_parent" != "$FFMPEG_PARENT_COMMIT" ||
          "$actual_tree" != "$CORRECTED_TREE" ]] ||
       ! git -C "$SOURCE_DIR" diff --quiet -- ||
       [[ -n "$untracked" ]]; then
        echo "existing source checkout does not exactly match the locked corrected tree" >&2
        exit 1
    fi
    printf '%s\n' "$SOURCE_DIR"
    exit 0
fi
if [[ -e "$SOURCE_DIR" ]]; then
    echo "refusing non-Git source path: $SOURCE_DIR" >&2
    exit 1
fi

mkdir -p "$(dirname -- "$SOURCE_DIR")"
git clone --filter=blob:none --no-checkout "$FFMPEG_GIT_URL" "$SOURCE_DIR"
git -C "$SOURCE_DIR" checkout --detach "$FFMPEG_PARENT_COMMIT"

actual_parent=$(git -C "$SOURCE_DIR" rev-parse HEAD)
actual_parent_tree=$(git -C "$SOURCE_DIR" rev-parse 'HEAD^{tree}')
if [[ "$actual_parent" != "$FFMPEG_PARENT_COMMIT" ||
      "$actual_parent_tree" != "$FFMPEG_PARENT_TREE" ]]; then
    echo "FFmpeg parent identity mismatch" >&2
    exit 1
fi

git -C "$SOURCE_DIR" apply --check "$UPSTREAM_PATCH"
git -C "$SOURCE_DIR" apply "$UPSTREAM_PATCH"
git -C "$SOURCE_DIR" add --all
actual_pr_tree=$(git -C "$SOURCE_DIR" write-tree)
if [[ "$actual_pr_tree" != "$DEPENDENT_PR_TREE" ]]; then
    echo "upstream PR tree mismatch: $actual_pr_tree" >&2
    exit 1
fi

git -C "$SOURCE_DIR" apply --check "$PATCH_FILE"
git -C "$SOURCE_DIR" apply "$PATCH_FILE"
git -C "$SOURCE_DIR" add --all
actual_correction_tree=$(git -C "$SOURCE_DIR" write-tree)
if [[ "$actual_correction_tree" != "$CORRECTION_TREE" ]]; then
    echo "encoder-correction source tree mismatch: $actual_correction_tree" >&2
    exit 1
fi

git -C "$SOURCE_DIR" apply --check "$ISOLATION_PATCH"
git -C "$SOURCE_DIR" apply "$ISOLATION_PATCH"
git -C "$SOURCE_DIR" add --all
actual_corrected_tree=$(git -C "$SOURCE_DIR" write-tree)
if [[ "$actual_corrected_tree" != "$CORRECTED_TREE" ]]; then
    echo "final isolated source tree mismatch: $actual_corrected_tree" >&2
    exit 1
fi
git -C "$SOURCE_DIR" diff --cached --check

printf '%s\n' "$SOURCE_DIR"
