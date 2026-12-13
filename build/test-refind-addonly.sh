#!/bin/bash
# Exercise the packaged ESP writer.
cd "$(dirname "$0")" || exit 1
exec python3 test-esp-refresh.py EspRefreshTests.test_fresh_and_upgrade_both_architectures
