#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
python_bin="${PYTHON:-python3}"

"${python_bin}" -m unittest discover \
    -s "${script_dir}" \
    -p 'test_*.py' \
    -v
