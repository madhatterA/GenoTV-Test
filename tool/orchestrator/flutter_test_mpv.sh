#!/usr/bin/env bash
# Run `flutter test` in a package whose tests load the real libmpv.
# Usage: tool/orchestrator/flutter_test_mpv.sh <package dir> [flutter test args...]
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
# Newest build wins, so a stale Release copy never shadows a fresh Debug engine.
fw="$(find "$repo/app/build/macos/Build/Products" -path '*GenoTV.app/Contents/Frameworks/Mpv.framework/Versions/A/Mpv' -print0 2>/dev/null | xargs -0 ls -t 2>/dev/null | head -1)"
fw="${fw%/Versions/A/Mpv}/Mpv"
[[ -n "$fw" ]] || { echo "no Mpv.framework: run 'cd app && flutter build macos --debug' first" >&2; exit 2; }
root="$(cd "$(dirname "$(readlink -f "$(command -v flutter)")")/.." && pwd)"
# media_kit's debug reference holder stores raw pointers in PID-named files.
# A fresh namespace prevents a reused PID from dereferencing a dead process.
test_tmp="$(mktemp -d "${TMPDIR:-/tmp}/flutter-test-mpv.XXXXXXXX")"
trap 'rm -rf "$test_tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export TMPDIR="$test_tmp"
cd "$1"; shift
# Every run's full output is kept, so a one-off failure can be diagnosed later.
log="/tmp/orch/test-logs/$(basename "$PWD")-$(date +%Y%m%d-%H%M%S)-$$.log"
mkdir -p "$(dirname "$log")"
PLAYBACK_LIBMPV="$fw" DYLD_FRAMEWORK_PATH="$(dirname "$(dirname "$fw")")" \
  "$root/bin/cache/dart-sdk/bin/dart" "$root/bin/cache/flutter_tools.snapshot" test "$@" 2>&1 | tee "$log"
exit "${PIPESTATUS[0]}"
