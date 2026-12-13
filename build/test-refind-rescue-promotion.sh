#!/bin/bash
# Exercise the packaged ESP writer.
cd "$(dirname "$0")" || exit 1
exec python3 test-esp-refresh.py EspRefreshTests.test_directives_pointer_and_rescue_bytes_across_both_switches
