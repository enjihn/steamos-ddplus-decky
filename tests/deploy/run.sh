#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

for test_script in \
    "$TEST_DIR/test-static-contract.sh" \
    "$TEST_DIR/test-managed-files.sh" \
    "$TEST_DIR/test-compatibility-gate.sh" \
    "$TEST_DIR/test-install-rollback.sh" \
    "$TEST_DIR/test-audio-stack-restart.sh" \
    "$TEST_DIR/test-persistence-guard.sh" \
    "$TEST_DIR/test-7.1-candidate.sh" \
    "$TEST_DIR/test-7.1-activation.sh"; do
    "$test_script"
done

printf 'all deployment tests: ok\n'
