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
for arg in "$@"; do
  case "$arg" in
    --dart-define=*)
      define="${arg#--dart-define=}"
      key="${define%%=*}"
      normalized="$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')"
      case "$normalized" in
        *secret*|*token*|*password*|*access_key*|*api_key*)
          echo "refusing credential dart-define: $key" >&2
          exit 2
          ;;
      esac
      ;;
  esac
done
run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }

# .env is KEY=value lines, not shell (values may hold spaces): read only the key needed.
env_get() { [ -f "$ROOT/.env" ] && sed -n "s/^$1=//p" "$ROOT/.env" | head -1 | tr -d "\r\"'" || true; }
DEFAULT_R2_PUBLIC_URL="https://pub-4d78ad69207b4443a6e9f16ac3a9d381.r2.dev"
R2_PUBLIC_URL="${R2_PUBLIC_URL:-$(env_get R2_PUBLIC_URL)}"
R2_PUBLIC_URL="$(printf '%s' "$R2_PUBLIC_URL" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
R2_PUBLIC_URL="${R2_PUBLIC_URL:-$DEFAULT_R2_PUBLIC_URL}"
case "$R2_PUBLIC_URL" in
  *\?*|*@*) echo "R2_PUBLIC_URL must not contain query credentials or user info" >&2; exit 2 ;;
  https://*.r2.dev|https://*.r2.dev/*|https://*.r2.cloudflarestorage.com|https://*.r2.cloudflarestorage.com/*) ;;
  *) echo "R2_PUBLIC_URL must be a valid HTTPS Cloudflare R2 public URL: $R2_PUBLIC_URL" >&2; exit 2 ;;
esac
APP_VERSION="$(sed -n 's/^version: *//p' "$ROOT/app/pubspec.yaml" | head -1 | tr -d '\r ')"
if [ -z "$APP_VERSION" ]; then
  echo "missing version in $ROOT/app/pubspec.yaml" >&2
  exit 2
fi
python3 "$ROOT/tool/audit_release_artifact.py" \
  --check-version-parity \
  --repo-root "$ROOT" \
  --expected-app-version "$APP_VERSION" \
  --require-app-version
BUILD_NAME="${APP_VERSION%%+*}"
BUILD_NUMBER="${APP_VERSION##*+}"
if [ "$BUILD_NUMBER" = "$APP_VERSION" ] || [ -z "$BUILD_NUMBER" ]; then BUILD_NUMBER="1"; fi
DEFINES=(
  --dart-define=GENOTV_DEBUG_LOG=true
  --dart-define=GENOTV_APP_VERSION="$APP_VERSION"
)
if [ -n "$R2_PUBLIC_URL" ]; then
  DEFINES+=(--dart-define=GENOTV_R2_PUBLIC_URL="$R2_PUBLIC_URL")
fi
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
    # Unsigned device build for compilation and privacy inspection; it cannot be installed.
    run env PATH="$HOME/tools/flutter-tvos/bin:$PATH" flutter-tvos build tvos --release --no-codesign --dart-define=GENOTV_DRIVER=tv "${BUILD_FLAGS[@]}" "${DEFINES[@]}" "$@"
    run sh -c "ditto build/tvos/Release-appletvos/Runner.app '$OUT/genotv_test-tvos.app'" ;;
  windows)
    # Built on the PC like the release script; the defines are passed through ssh.
    run ssh windows "cd \"\$env:USERPROFILE/vp/test_app\" && (flutter pub get || flutter pub get --offline) && flutter build windows --release ${BUILD_FLAGS[*]} ${DEFINES[*]} $*" ;;
  *) echo "unknown target $TARGET" >&2; exit 2 ;;
esac
echo "done: $TARGET (release)"
