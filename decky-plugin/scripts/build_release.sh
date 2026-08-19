#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
plugin_dir=$(cd -- "$script_dir/.." && pwd -P)
repo_root=$(cd -- "$plugin_dir/.." && pwd -P)
runtime_archive=
source_archive=

while (($#)); do
    case $1 in
        --runtime-archive) runtime_archive=${2:?}; shift 2 ;;
        --source-archive) source_archive=${2:?}; shift 2 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done

[[ -f $runtime_archive && -f $source_archive ]] || {
    printf 'usage: %s --runtime-archive PATH --source-archive PATH\n' "$0" >&2
    exit 2
}

python3 "$script_dir/prepare_runtime.py" \
    --runtime-archive "$runtime_archive" \
    --source-archive "$source_archive" \
    --plugin-dir "$plugin_dir"

(
    cd "$plugin_dir"
    pnpm install --frozen-lockfile
    pnpm test
)

python3 "$script_dir/package_plugin.py" \
    --repo-root "$repo_root" \
    --source-archive "$source_archive" \
    --output-dir "$repo_root/release"

printf 'Decky release created under %s/release\n' "$repo_root"
