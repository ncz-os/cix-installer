#!/bin/bash
# Exercise the packaged ESP writer.
cd "$(dirname "$0")" || exit 1
exec python3 test-esp-refresh.py EspRefreshTests.test_new_release_and_newest_selection
