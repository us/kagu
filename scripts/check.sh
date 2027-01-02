#!/bin/sh
# The whole check: build and selftest. Run it before a merge or a release.
set -eu
cd "$(dirname "$0")/.."
[ "$(uname)" = Darwin ] || { echo "check.sh: needs macOS, Kagu does not build elsewhere" >&2; exit 1; }
swift build
.build/debug/Recorder --selftest
