#!/usr/bin/env bash
# Static extra engine libraries for one target, from pinned source (owner 2026-11-06: full engine):
# libdvdcss, libdvdread, libdvdnav (DVD), libudfread + libbluray (Blu-ray), lcms2 (ICC colour), and
# libdovi (Dolby Vision RPU, only when a Rust target is given). Everything is static so it links into
# libmpv/libplacebo and no new framework or .so has to ship.
# Usage: build_engine_extras.sh <name> <meson-cross-file> <prefix> [rust-target]
set -euo pipefail
name=$1 cross=$2 prefix=$3 rust_target=${4:-}
cache=${ENGINE_EXTRAS_CACHE:-/tmp/vp-engine-extras}
src="$cache/src"
mkdir -p "$src" "$prefix"
fetch() {
  local dir=$1 url=$2 tag=$3 pin=$4
  [ -d "$src/$dir/.git" ] || git clone -q --depth 1 --branch "$tag" "$url" "$src/$dir"
  test "$(git -C "$src/$dir" rev-parse HEAD)" = "$pin" || { echo "Wrong revision for $dir" >&2; exit 1; }
}
fetch libdvdcss https://code.videolan.org/videolan/libdvdcss 1.5.0 c838ca97553aeb8505b7baf02b9a90f8505de212
fetch libdvdread https://code.videolan.org/videolan/libdvdread 7.1.1 8e43bfea6cc731f48902ce55e41c540b497b6a84
fetch libdvdnav https://code.videolan.org/videolan/libdvdnav 7.0.0 38238caf599dc9405eddf1531c858c725015f776
fetch libudfread https://code.videolan.org/videolan/libudfread 1.2.0 c3cd5cbb097924557ea4d9da1ff76a74620c51a8
fetch libbluray https://code.videolan.org/videolan/libbluray 1.5.1 a24f4fad4d62893de647abc8671397747b2359dd
fetch lcms2 https://github.com/mm2/Little-CMS lcms2.20 7717fce0d85447ef3b2df0cca2e99207c15eeecd
fetch dovi_tool https://github.com/quietvoid/dovi_tool libdovi-3.4.0 d1abe0e27ff2c7ab3339614d06db9f8a058af6b2

# Only this prefix: never pick up host (Homebrew) libraries.
export PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
meson_lib() {
  local dir=$1; shift
  local build="$cache/build-$name/$dir"
  rm -rf "$build"
  meson setup "$build" "$src/$dir" --cross-file "$cross" --prefix "$prefix" --libdir lib \
    --buildtype release -Ddefault_library=static "$@"
  GIT_DIR="$src/$dir/.git" meson compile -C "$build" -j4  # ChangeLog targets run git log in the build dir
  meson install -C "$build"
}
# libdvdcss only talks to physical DVD drives; iOS/tvOS have none (and no drive ioctls), so DVD images there
# use libdvdread without it (unencrypted discs only).
case "$name" in
  ios*|tvos*) dvdcss=disabled ;;
  *) dvdcss=enabled; meson_lib libdvdcss -Denable_docs=false ;;
esac
meson_lib libdvdread -Denable_docs=false -Dlibdvdcss=$dvdcss
meson_lib libdvdnav -Denable_docs=false -Denable_examples=false
meson_lib libudfread -Denable_examples=false
# DiskArbitration (disc mount lookup) exists only on macOS: iOS/tvOS use libbluray's generic mount.c.
git -C "$src/libbluray" checkout -q -- meson.build src/meson.build src/libbluray/bdj/bdj.c
python3 - "$src/libbluray" <<'PY2'
import sys
from pathlib import Path
root = Path(sys.argv[1])
p = root / 'meson.build'
s = p.read_text()
old = "    extra_dependencies += dependency('appleframeworks',\n        modules: ['CoreFoundation', 'DiskArbitration'])"
assert old in s
p.write_text(s.replace(old, "    has_da = cc.has_header('DiskArbitration/DiskArbitration.h')\n"
    "    extra_dependencies += dependency('appleframeworks',\n"
    "        modules: has_da ? ['CoreFoundation', 'DiskArbitration'] : ['CoreFoundation'])"))
p = root / 'src/meson.build'
s = p.read_text()
old = "        'file/mount_darwin.c',\n    )"
assert old in s
p.write_text(s.replace(old, "    )\n    libbluray_src += files(has_da ? 'file/mount_darwin.c' : 'file/mount.c')"))
# tvOS forbids vfork/execl (macOS Java lookup for BD-J menus): there the lookup finds no Java.
p = root / 'src/libbluray/bdj/bdj.c'
s = p.read_text()
old = "#if defined(__APPLE__) && !defined(HAVE_BDJ_J2ME)\n\n#define MACOS_JAVA_HOME"
assert old in s
p.write_text(s.replace(old, "#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n"
    "#if defined(__APPLE__) && !defined(HAVE_BDJ_J2ME) && TARGET_OS_TV\n"
    "static char *_java_home_macos(void) { return NULL; }\n"
    "#elif defined(__APPLE__) && !defined(HAVE_BDJ_J2ME)\n\n#define MACOS_JAVA_HOME"))
PY2
meson_lib libbluray -Denable_docs=false -Denable_tools=false -Denable_devtools=false -Denable_examples=false \
  -Dbdj_jar=disabled -Dembed_udfread=false -Dfontconfig=disabled -Dfreetype=disabled -Dlibxml2=disabled
meson_lib lcms2 -Dtests=disabled -Djpeg=disabled -Dtiff=disabled -Dutils=false

if [ -n "$rust_target" ]; then
  case "$name:$rust_target" in
    *:*tvos*) cargo_cmd=(cargo +nightly cinstall -Zbuild-std=std,panic_abort) ;;
    # The Windows recipe selects nightly and remaps the std sources along with libdovi.
    windows:*) cargo_cmd=(cargo cinstall -Zbuild-std=std,panic_abort) ;;
    *) cargo_cmd=(cargo cinstall) ;;
  esac
  case "$name:$rust_target" in
    macos-*:*apple-darwin|ios:*apple-ios|iossimulator:*apple-ios-sim|tvos:*apple-tvos|tvossimulator:*apple-tvos-sim)
      # Keep user flags intact while hiding the local Cargo registry, Rust sysroot and crate workspace.
      rustc_cmd=(rustc)
      [[ "$name:$rust_target" == tvos:* ]] && rustc_cmd+=(+nightly)
      cargo_home=${CARGO_HOME:-${HOME:?HOME must be set}/.cargo}
      mkdir -p "$cargo_home"
      cargo_home=$(cd "$cargo_home" && pwd -P)
      rust_sysroot=$("${rustc_cmd[@]}" --print sysroot)
      rust_sysroot=$(cd "$rust_sysroot" && pwd -P)
      rust_workspace=$(cd "$src/dovi_tool/dolby_vision" && pwd -P)
      rust_path_flags=("--remap-path-prefix=$cargo_home=./cargo-registry"
        "--remap-path-prefix=$rust_sysroot=./rust-sysroot"
        "--remap-path-prefix=$rust_workspace=.")
      if [[ ${CARGO_ENCODED_RUSTFLAGS+x} ]]; then
        for flag in "${rust_path_flags[@]}"; do
          CARGO_ENCODED_RUSTFLAGS+="${CARGO_ENCODED_RUSTFLAGS:+$'\x1f'}$flag"
        done
        export CARGO_ENCODED_RUSTFLAGS
      else
        printf -v rust_flags '%q ' "${rust_path_flags[@]}"
        export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }${rust_flags% }"
      fi
      ;;
  esac
  (cd "$src/dovi_tool/dolby_vision" && "${cargo_cmd[@]}" --release --locked --library-type staticlib \
    --target "$rust_target" --target-dir "$cache/build-$name/dovi" --prefix "$prefix" --libdir lib)
fi

# Static archives: fold the private link lines into the public ones so consumers that do not ask
# pkg-config for --static (mpv, libplacebo) still get every library they need.
python3 - "$prefix/lib/pkgconfig" <<'PY'
import re, sys
from pathlib import Path
for pc in Path(sys.argv[1]).glob('*.pc'):
    lines = pc.read_text().splitlines()
    fields = {}
    for line in lines:
        m = re.match(r'(Libs|Libs\.private|Requires|Requires\.private):\s*(.*)', line)
        if m:
            fields[m[1]] = m[2]
    libs = ' '.join(filter(None, [fields.get('Libs'), fields.get('Libs.private')]))
    reqs = ', '.join(filter(None, [fields.get('Requires'), fields.get('Requires.private')]))
    out = [l for l in lines if not re.match(r'(Libs|Libs\.private|Requires|Requires\.private):', l)]
    out.append('Libs: ' + libs)
    if reqs:
        out.append('Requires: ' + reqs)
    pc.write_text('\n'.join(out) + '\n')
PY
find "$prefix/lib" -maxdepth 1 \( -name '*.dylib' -o -name '*.so*' \) -delete
echo "engine extras for $name in $prefix"
