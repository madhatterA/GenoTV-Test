#!/usr/bin/env bash
# Stage committed sources and already-verified native outputs away from runner identity paths.
set -euo pipefail

archive="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
case "${RUNNER_OS:?}" in
  Windows) parent="$(cygpath -u "${SystemDrive:-${SYSTEMDRIVE:?}}\\")" ;;
  Linux|macOS) parent=/tmp ;;
  *) echo 'Unsupported release runner' >&2; exit 1 ;;
esac
stage="$(mktemp -d "${parent%/}/genotv-build.XXXXXXXX")"
mkdir "$stage/source" "$stage/pub-cache"
git archive HEAD app test_app packages | tar -xf - -C "$stage/source"
tar -xzf "$archive" -C "$stage/source"
source_path="$stage/source"
pub_cache="$stage/pub-cache"
if [[ "$RUNNER_OS" == Windows ]]; then
  source_path="$(cygpath -m "$source_path")"
  pub_cache="$(cygpath -m "$pub_cache")"
fi
printf 'GENOTV_BUILD_ROOT=%s\nPUB_CACHE=%s\n' "$source_path" "$pub_cache" >> "${GITHUB_ENV:?}"
