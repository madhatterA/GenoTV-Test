#!/usr/bin/env bash
# Builds the GenoTV Test app for one device, always in release mode (a debug build on Android runs JIT:
# ~1 GB memory and slow frames, log 2026-11-09), with the public Cloudflare R2 URL from .env (or default)
# and the verbose debug log. Output goes to build_out/.
#   tool/build_test_app.sh <macos|ios|tvos|android-phone|android-tv|windows> [--dry-run] [extra flutter args]
# Extra arguments are passed to Flutter.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${1:?target: macos|ios|tvos|android-phone|android-tv|windows}"; shift
DRY=0
if [ "${1:-}" = "--dry-run" ]; then DRY=1; shift; fi
run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }

# .env is KEY=value lines, not shell (values may hold spaces): read only the key needed.
env_get() { [ -f "$ROOT/.env" ] && sed -n "s/^$1=//p" "$ROOT/.env" | head -1 | tr -d "\r\"'" || true; }
R2_PUBLIC_URL="${R2_PUBLIC_URL:-$(env_get R2_PUBLIC_URL)}"
APP_VERSION="$(sed -n 's/^version: *//p' "$ROOT/test_app/pubspec.yaml" | head -1 | tr -d '\r ')"
BUILD_NAME="${APP_VERSION%%+*}"
BUILD_NUMBER="${APP_VERSION##*+}"
if [ "$BUILD_NUMBER" = "$APP_VERSION" ]; then BUILD_NUMBER="1"; fi
DEFINES=(
  --dart-define=GENOTV_DEBUG_LOG=true
  --dart-define=GENOTV_APP_VERSION="$APP_VERSION"
  --dart-define=GENOTV_R2_PUBLIC_URL="$R2_PUBLIC_URL"
)
BUILD_FLAGS=(
  --build-name="$BUILD_NAME"
  --build-number="$BUILD_NUMBER"
)
OUT="${GENOTV_BUILD_OUT:-$ROOT/build_out}"; mkdir -p "$OUT"
cd "$ROOT/test_app"
case "$TARGET" in
  android-phone)
    run flutter build apk --release "${BUILD_FLAGS[@]}" "${DEFINES[@]}" "$@"
    run cp build/app/outputs/flutter-apk/app-release.apk "$OUT/genotv_test-phone.apk" ;;
  android-tv)
    # Mi Box S is 32-bit (armeabi-v7a); TCL and newer boxes are arm64.
    run flutter build apk --release --split-per-abi --dart-define=GENOTV_DRIVER=tv "${BUILD_FLAGS[@]}" "${DEFINES[@]}" "$@"
    run cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk "$OUT/genotv_test-tv.apk"
    run cp build/app/outputs/flutter-apk/app-armeabi-v7a-release.apk "$OUT/genotv_test-tv-armv7.apk" ;;
  macos)
    run flutter build macos --release "${BUILD_FLAGS[@]}" "${DEFINES[@]}" "$@"
    # ditto overwrites in place: the loop never runs rm (owner 2026-11-10).
    run sh -c "ditto build/macos/Build/Products/Release/*.app '$OUT/genotv_test-macos.app'" ;;
  ios)
    # An .ipa, never a bare .app (owner): Payload/Runner.app zip. Unsigned unless IOS_SIGN=1 (Xcode team set),
    # which an agent needs to install it on the iPhone with xcrun devicectl.
    if [ "${IOS_SIGN:-0}" = 1 ]; then SIGN=(); else SIGN=(--no-codesign); fi
    run flutter build ios --release "${SIGN[@]}" "${BUILD_FLAGS[@]}" "${DEFINES[@]}" "$@"
    run sh -c "mkdir -p build/ipa-payload/Payload && ditto build/ios/iphoneos/Runner.app build/ipa-payload/Payload/Runner.app && cd build/ipa-payload && zip -qry -FS '$OUT/genotv_test-ios.ipa' Payload" ;;
  tvos)
    # Development-signed for the paired Apple TV; install with xcrun devicectl (tool/release/tvos_install.sh).
    run env PATH="$HOME/tools/flutter-tvos/bin:$PATH" flutter-tvos build tvos --release -d "${TVOS_DEVICE:-00008110-001E21642106801E}" --dart-define=GENOTV_DRIVER=tv "${BUILD_FLAGS[@]}" "${DEFINES[@]}" "$@"
    run sh -c "ditto build/tvos/Release-appletvos/Runner.app '$OUT/genotv_test-tvos.app'" ;;
  windows)
    # Built on the PC like the release script; the defines are passed through ssh.
    run ssh "${GENOTV_WINDOWS_SSH_HOST:?Set GENOTV_WINDOWS_SSH_HOST}" "cd <repo>/test_app && (flutter pub get || flutter pub get --offline) && flutter build windows --release ${BUILD_FLAGS[*]} ${DEFINES[*]} $*" ;;
  *) echo "unknown target $TARGET" >&2; exit 2 ;;
esac
echo "done: $TARGET (release)"
