#!/usr/bin/env bash
# The AirPlay hand-off rules import nothing but Foundation — the AVPlayer engine and the route
# follower are iOS only — so they compile and run with swiftc alone, against no device.
set -euo pipefail
cd "$(dirname "$0")/../.."
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/streamyfin-airplay.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT
swiftc -module-cache-path "$test_dir/modules" \
  modules/mpv-player/ios/AirPlay/AirPlayHandoff.swift tests/native/AirPlayHandoffTests.swift \
  -o "$test_dir/test"
"$test_dir/test"
