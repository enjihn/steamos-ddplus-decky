#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
python3 "$ROOT/tests/test_patch_contract.py"

if [[ $# -gt 0 ]]; then
    python3 "$ROOT/tests/test_encoder.py" "$1"
fi
