#!/usr/bin/env bash
# Analyze and test every package in the workspace. Exits non-zero on the first failure.
# Usage: bash tool/check.sh [--build]
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
TARGETS=(packages/core packages/contracts packages/persistence packages/playback \
         packages/transport packages/ui packages/platform_services \
         packages/content_sources app)
FAILED=0

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
fail() { printf '\033[31mFAIL: %s\033[0m\n' "$1"; FAILED=1; }

for t in "${TARGETS[@]}"; do
  step "pub get: $t"
  ( cd "$ROOT/$t" && flutter pub get >/dev/null ) || { fail "pub get $t"; break; }
done
[ "$FAILED" -ne 0 ] && exit 1

for t in "${TARGETS[@]}"; do
  step "analyze: $t"
  ( cd "$ROOT/$t" && flutter analyze ) || fail "analyze $t"
done

for t in "${TARGETS[@]}"; do
  # Only run tests where a package actually has some. An empty test/ is not a failure;
  # a package with no tests yet is a phase that has not run, not a broken package.
  if compgen -G "$ROOT/$t/test/*_test.dart" >/dev/null; then
    step "test: $t"
    # Flutter's test runner exits zero when markTestSkipped() is used. That is
    # not closure for native playback/transport tests, so retain the output
    # and turn any skip into a failed check instead of reporting a false green.
    log_file="$(mktemp "${TMPDIR:-/tmp}/video-player-test.XXXXXX")"
    if ! ( cd "$ROOT/$t" && flutter test >"$log_file" 2>&1 ); then
      fail "test $t"
    fi
    cat "$log_file"
    if grep -nE '(^|[[:space:]])Skip:|~[0-9]+:' "$log_file" >/dev/null; then
      fail "test $t (skipped tests are not closure)"
    fi
    rm -f "$log_file"
  fi
done

if [ "${1:-}" = "--build" ]; then
  case "$(uname -s)" in
    Darwin) PLATFORM=macos ;;
    Linux)  PLATFORM=linux ;;
    *)      PLATFORM=windows ;;
  esac
  step "build: $PLATFORM (debug)"
  ( cd "$ROOT/app" && flutter build "$PLATFORM" --debug ) || fail "build $PLATFORM"
fi

if [ "$FAILED" -ne 0 ]; then
  printf '\n\033[31mcheck.sh: FAILED\033[0m\n'; exit 1
fi
printf '\n\033[32mcheck.sh: OK\033[0m\n'
