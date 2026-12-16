#!/usr/bin/env bash
# media_kit v1.1.7 default recipe, with EGL, AudioTrack, audio-filter and H.264 framing fixes.
set -euo pipefail
abi=${ANDROID_ABI:-arm64-v8a}
case "$abi" in
  arm64-v8a) arch=arm64; ffmpeg_build=_build-arm64; triple=aarch64-linux-android ;;
  armeabi-v7a) arch=armv7l; ffmpeg_build=_build; triple=armv7a-linux-androideabi ;;
  x86_64) arch=x86_64; ffmpeg_build=_build-x64; triple=x86_64-linux-android ;;
  *) echo "Unsupported Android ABI: $abi" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/../../.." && pwd)
cache=${LIBMPV_ANDROID_CACHE:-/tmp/vp-libmpv-android-recipe-v1.1.7}
if [ "$abi" != arm64-v8a ]; then cache="$cache-$abi"; fi
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}
ndk="$sdk/ndk/25.2.9519653"
pin=fe8c3ac1a91c09aa6fb1deccbc833f1bafa54768
jobs=${LIBMPV_ANDROID_JOBS:-2}
case "$jobs" in 2|3|4) ;; *) echo 'Use 2–4 build jobs' >&2; exit 1;; esac
case $(uname -s) in Darwin) host=darwin-x86_64;; Linux) host=linux-x86_64;; *) exit 1;; esac
toolchain="$ndk/toolchains/llvm/prebuilt/$host"
test -x "$toolchain/bin/${triple}21-clang"
for tool in git meson ninja cmake pkg-config python3 make autoreconf automake; do command -v "$tool" >/dev/null; done
if [ "$host" = darwin-x86_64 ]; then
  for tool in gsed ginstall glibtoolize; do command -v "$tool" >/dev/null; done
fi
if [ ! -d "$cache/.git" ]; then
  git init "$cache"
  git -C "$cache" remote add origin https://github.com/media-kit/libmpv-android-video-build.git
  git -C "$cache" fetch --depth 1 origin "$pin"
  git -C "$cache" checkout --detach "$pin"
fi
test "$(git -C "$cache" rev-parse HEAD)" = "$pin"
cd "$cache/buildscripts"
export VP_ANDROID_NDK="$ndk" VP_ANDROID_TOOLCHAIN="$toolchain" cores="$jobs" NOCONFIGURE=1
# Host adaptation only: SDK tools are already installed; target recipe unchanged.
git -C "$cache" checkout -- buildscripts/include/path.sh buildscripts/build.sh
git -C "$cache" checkout -- buildscripts/scripts
python3 - <<'PY'
from pathlib import Path
p = Path('include/path.sh')
s = p.read_text()
s = s.replace('toolchain=$(echo "$DIR/sdk/android-sdk-linux/ndk/$v_ndk/toolchains/llvm/prebuilt/"*)',
              'toolchain="$VP_ANDROID_TOOLCHAIN"')
p.write_text(s)
p = Path('build.sh')
p.write_text(p.read_text().replace('sudo chmod', 'chmod'))
for p in Path('scripts').glob('*.sh'):
    p.write_text(p.read_text().replace('meson setup $build',
        'meson setup --reconfigure $build --prefix=/usr/local --libdir=lib')
        .replace('-Dlibmpv=true', '-Dlibmpv=true -Dc_link_args="-Wl,-Bsymbolic -L$prefix_dir/extras/lib -liconv"'))  # FFmpeg 6.0 aarch64 tx_float_neon.S needs it with mpv 0.36
PY
fetch() {
  local name=$1 url=$2 ref=$3
  local expected
  expected=$(awk -v name="$name" '$1 == name {print $2}' "$root/packages/playback/native/android/source-pins.txt")
  test -n "$expected"
  if [ ! -d "deps/$name/.git" ]; then
    git init "deps/$name"
    git -C "deps/$name" remote add origin "$url"
    git -C "deps/$name" fetch --depth 1 origin "$expected"
    git -C "deps/$name" checkout --detach FETCH_HEAD
  fi
  test "$(git -C "deps/$name" rev-parse HEAD)" = "$expected" || {
    echo "Wrong cached revision for $name (recipe ref $ref): expected $expected" >&2; exit 1;
  }
  # These are owned build-cache checkouts; pins must govern source bytes as well
  # as commit labels. Keep ignored build products, reset tracked source edits.
  git -C "deps/$name" reset --hard "$expected"
}
# These are precisely dep_mpv and its transitive default dependencies in depinfo.sh.
export ENCODERS_GPL=
. include/depinfo.sh
fetch mbedtls https://github.com/Mbed-TLS/mbedtls.git "v$v_mbedtls"
fetch dav1d https://code.videolan.org/videolan/dav1d.git "$v_dav1d"
fetch libxml2 https://gitlab.gnome.org/GNOME/libxml2.git "v$v_libxml2"
fetch ffmpeg https://github.com/FFmpeg/FFmpeg.git "n$v_ffmpeg"
fetch freetype https://gitlab.freedesktop.org/freetype/freetype.git "VER-$v_freetype"
fetch fribidi https://github.com/fribidi/fribidi.git "v$v_fribidi"
fetch harfbuzz https://github.com/harfbuzz/harfbuzz.git "$v_harfbuzz"
fetch libass https://github.com/libass/libass.git "$v_libass"
fetch mpv https://github.com/mpv-player/mpv.git "$v_mpv"
test "$(git -C deps/mpv rev-parse HEAD)" = f4210f84906c3b00a65fba198c8127b6757b9350  # mpv v0.36.0, same as macOS/iOS
./patch.sh
git -C deps/mpv apply "$root/packages/playback/native/android/patches/egl-zero-context-flags.patch"
git -C deps/mpv apply "$root/packages/playback/native/android/patches/audiotrack-sink-rate.patch"
git -C deps/mpv apply "$root/packages/playback/native/android/patches/android-mediacodec-overlay.patch"
git -C deps/ffmpeg apply "$root/packages/playback/native/android/patches/h264-annexb-four-byte-startcodes.patch"
git -C deps/mpv apply "$root/packages/playback/native/android/patches/mpv-dovi-config.patch"
git -C deps/ffmpeg apply "$root/packages/playback/native/android/patches/ffmpeg-dovi-mediacodec.patch"
git -C deps/ffmpeg apply "$root/packages/playback/native/common/ffmpeg-dav1-tag.patch"
cp "$root/packages/playback/native/android/dovi_choice.h" deps/ffmpeg/libavcodec/vp_dovi_choice.h
# mpv's runtime version uses git describe, not Meson's VERSION project file.
version=$(git -C deps/mpv show HEAD:VERSION | tr -d '\n')
git -C deps/mpv tag -f "v$version-vp-egl-zero-flags-1-audio-rates-1-overlay-1" f4210f84906c3b00a65fba198c8127b6757b9350
cp flavors/full.sh scripts/ffmpeg.sh
python3 - <<'PY'
from pathlib import Path
import re
# Full engine (owner 2026-11-06): every FFmpeg component, GPL + nonfree, GPL mpv.
p = Path('scripts/ffmpeg.sh')
s = p.read_text()
for flag in ['--disable-gpl', '--disable-nonfree', '--disable-muxers', '--disable-encoders', '--disable-protocols',
             '--disable-filters', '--disable-swscale-alpha', '--disable-gray', '--enable-small']:
    s = s.replace('\t' + flag + ' \\\n', '')
# Drop the per-component whitelist lines; everything is on now.
s = re.sub(r'\t--enable-(filter|protocol|encoder|decoder|demuxer|muxer|parser)=[^\n]*\\\n', '', s)
s = s.replace('--ranlib=$RANLIB', '--ranlib=$RANLIB --nm=llvm-nm').replace(
    '--enable-version3 \\', '--enable-version3 --enable-gpl --enable-nonfree --enable-encoders --enable-muxers '
    '--enable-protocols --enable-filters --enable-gray \\')
assert '--disable-filters' not in s and '--enable-gpl' in s, s
assert '--enable-postproc' not in s and '--disable-postproc' in s, s
p.write_text(s)
p = Path('scripts/mpv.sh')
# Static extras (uchardet, DVD, Blu-ray, lcms2) in $prefix_dir/extras; pkg-config's sysroot is $prefix_dir,
# so their .pc files say prefix=/extras.
extras = r'''unset CC CXX # meson wants these unset
extras="$prefix_dir/extras"
bash "$VP_ROOT/packages/playback/tool/build_engine_extras.sh" "android-$VP_ABI" "$prefix_dir/crossfile.txt" "$extras"
cmake -S "$VP_ROOT_CACHE/deps/uchardet" -B "$extras/../uchardet-build" -G Ninja \
	-DCMAKE_TOOLCHAIN_FILE="$VP_ANDROID_NDK/build/cmake/android.toolchain.cmake" -DANDROID_ABI="$VP_ABI" \
	-DANDROID_PLATFORM=android-21 -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_BINARY=OFF \
	-DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$extras" -DCMAKE_INSTALL_LIBDIR=lib
cmake --build "$extras/../uchardet-build" && cmake --install "$extras/../uchardet-build"
sed -i.bak 's|^Libs: \(.*\)|Libs: \1 -lc++_static -lc++abi|' "$extras/lib/pkgconfig/uchardet.pc"
for pc in "$extras"/lib/pkgconfig/*.pc; do sed -i.bak "s|^prefix=.*|prefix=/extras|" "$pc"; done
rm -f "$extras"/lib/pkgconfig/*.bak
# Meson ignores PKG_CONFIG_PATH for cross builds: link them into the searched directory.
ln -sf "$extras"/lib/pkgconfig/*.pc "$prefix_dir/lib/pkgconfig/"
# GNU libiconv (Android API 21 has no iconv; mpv needs it for subtitle charset conversion and uchardet).
iconv_src="$extras/../libiconv-1.18"
if [ ! -f "$extras/lib/libiconv.a" ]; then
	curl -sfL https://ftp.gnu.org/gnu/libiconv/libiconv-1.18.tar.gz -o "$extras/../libiconv-1.18.tar.gz"
	echo "3b08f5f4f9b4eb82f151a7040bfd6fe6c6fb922efe4b1659c66ea933276965e8  $extras/../libiconv-1.18.tar.gz" | shasum -a 256 -c -
	rm -rf "$iconv_src" && tar -xf "$extras/../libiconv-1.18.tar.gz" -C "$extras/.."
	(cd "$iconv_src" && CC="$(awk -F"'" '/^c =/{print $2}' "$prefix_dir/crossfile.txt")" AR=llvm-ar RANLIB=llvm-ranlib \
		./configure --host="$ndk_triple" --prefix="$extras" --enable-static --disable-shared --disable-nls && make -j4 && make install)
fi
'''
p.write_text(p.read_text().replace('-Dgpl=false', '-Dgpl=true -Dc_args=-I$prefix_dir/extras/include -Duchardet=enabled -Dlcms2=enabled -Dlibbluray=enabled -Ddvdnav=enabled')
             .replace('-Diconv=disabled', '-Diconv=enabled').replace('unset CC CXX # meson wants these unset\n', extras, 1))
assert '-Ddvdnav=enabled' in p.read_text() and 'build_engine_extras' in p.read_text()
PY
fetch uchardet https://gitlab.freedesktop.org/uchardet/uchardet.git v0.0.8
export VP_ROOT="$root" VP_ABI="$abi" VP_ROOT_CACHE="$cache/buildscripts"
bash -e build.sh --arch "$arch"
fetch media-kit-android-helper https://github.com/media-kit/media-kit-android-helper.git 42054e5d479f39ccbb0ae604862e2bcaf59b74c2
test "$(git -C deps/media-kit-android-helper rev-parse HEAD)" = 42054e5d479f39ccbb0ae604862e2bcaf59b74c2
cmake -S deps/media-kit-android-helper/app/src/main/cpp -B helper-$abi -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$ndk/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI="$abi" -DANDROID_PLATFORM=android-21 -DCMAKE_BUILD_TYPE=Release
cmake --build helper-$abi --parallel "$jobs"
dest="$root/packages/media_kit_libs_android_video/android/src/main/jniLibs/$abi"
mkdir -p "$dest"
cp -L prefix/$abi/lib/libmpv.so "$dest/libmpv.so"
cp helper-$abi/libmediakitandroidhelper.so "$dest/"
"$toolchain/bin/llvm-strip" --strip-debug --strip-unneeded "$dest"/*.so
if [ "$abi" = armeabi-v7a ]; then
  # The pinned NDK records __FILE__ for abort diagnostics. The build tools also
  # embed their arguments in version logs. Keep those strings and their offsets.
  python3 - "$toolchain/bin/llvm-readelf" "$PWD" "$host" "$dest/libmpv.so" "$dest/libmediakitandroidhelper.so" <<'PY'
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys

# NDK r25c (25.2.9519653) libc++abi.a embeds the buildbot __FILE__ for abort_message.cpp:
# - darwin-x86_64: /Volumes/Android/buildbot/src/android/ndk-r25-release/toolchain/llvm-project/libcxx/../../../toolchain/llvm-project/libcxxabi/src/abort_message.cpp (147B)
# - linux-x86_64:  /buildbot/src/android/ndk-r25-release/toolchain/llvm-project/libcxx/../../../toolchain/llvm-project/libcxxabi/src/abort_message.cpp (131B)
expected_by_host = {
    "darwin-x86_64": "60fd666e15df97c9841c94cf516dd0c4783e7d9e96bb308e0563b6888578169d",
    "linux-x86_64": "a6273f763f60c35c60761c54d4cfdacdaf59e3bdd9945c651196ecebfa7feea4",
}
expected = expected_by_host[sys.argv[3]]
filename = b"abort_message.cpp"
build_dir = Path(sys.argv[2])
prefixes = {os.fsencode(folder) + b"/" for folder in (build_dir, build_dir.resolve())}
updates = []
for name in sys.argv[4:]:
    path = Path(name)
    data = path.read_bytes()
    sections = subprocess.check_output([sys.argv[1], "--wide", "--sections", name], text=True)
    rodata = next(line.split() for line in sections.splitlines() if " .rodata " in line)
    kind, _, offset, size, _, flags = rodata[rodata.index(".rodata") + 1:][:6]
    start, end = int(offset, 16), int(offset, 16) + int(size, 16)
    if (data[:6] != b"\x7fELF\x01\x01" or data[18:20] != b"\x28\x00"
        or kind != "PROGBITS" or "W" in flags or "X" in flags):
        raise SystemExit(
            f"Unexpected ARMv7 ELF layout in {path.name}: "
            f"class={data[4] if len(data) > 4 else 'missing'} "
            f"data={data[5] if len(data) > 5 else 'missing'} "
            f"machine={int.from_bytes(data[18:20], 'little') if len(data) >= 20 else 'missing'} "
            f"rodata_type={kind} rodata_flags={flags} rodata_range={start}:{end} file_size={len(data)}"
        )

    strings = data[start:end]
    hits = list(re.finditer(rb"(?<=\0)/[^\0]{1,300}/abort_message\.cpp(?=\0)", data))
    if hits:
        for hit in hits:
            actual = hashlib.sha256(hit[0]).hexdigest()
            if actual != expected:
                raise SystemExit(
                    f"Unexpected NDK diagnostic string hash in {path.name}: "
                    f"count={len(hits)} bytes={len(hit[0])} sha256={actual} expected_sha256={expected}"
                )
            if not start <= hit.start() < hit.end() < end:
                raise SystemExit(
                    f"NDK diagnostic string is outside read-only data in {path.name}: "
                    f"count={len(hits)} start={hit.start()} end={hit.end()} rodata_range={start}:{end}"
                )
        # NDK libc++abi contains duplicate copies; rewrite each pinned copy without moving offsets.
        for hit in reversed(hits):
            replacement = filename.ljust(len(hit[0]) - len(filename), b"\0") + filename
            strings = strings[:hit.start()-start] + replacement + strings[hit.end()-start:]

    assert len(strings) == end - start
    data = data[:start] + strings + data[end:]
    for prefix in prefixes:
        # Strip survivors outside the known metadata strings too. The exact,
        # fixed-width substitution cannot move ELF offsets or alter other bytes.
        replacement = b"build".ljust(len(prefix) - 1, b"_") + b"/"
        data = data.replace(prefix, replacement)
        if prefix in data:
            raise SystemExit(f"Unrecognized build path in {path.name}")
    updates.append((path, data))
for path, data in updates:
    path.write_bytes(data)
PY
fi
# A symbol no NEEDED library provides makes Android's dlopen fail, which media_kit
# reports as "Cannot find libmpv.so" (2026-11-06: libpostproc's pp_* functions).
unresolved=$("$toolchain/bin/llvm-nm" -D --undefined-only "$dest/libmpv.so" | awk '{print $NF}' \
  | grep -v '@' | grep -Ev '^(ANativeWindow_|AHardwareBuffer_|SL_IID_|egl|slCreateEngine$)' || true)
if [ -n "$unresolved" ]; then
  echo "libmpv.so ($abi) has unresolved symbols:" >&2; echo "$unresolved" >&2; exit 1
fi
{
  echo "recipe=$pin ndk=$v_ndk flavour=default abi=$abi jobs=$jobs"
  for dep in mbedtls dav1d libxml2 ffmpeg freetype fribidi harfbuzz libass mpv media-kit-android-helper; do
    echo "$dep=$(git -C "deps/$dep" rev-parse HEAD)"
  done
  echo 'overlay=vo-mediacodec-embed-overlay-surface alpha=premultiplied software-osd=mp_draw_sub_bitmaps'
  grep -E '^#define (CONFIG_(PGSSUB|DVDSUB|DVBSUB)_DECODER|CONFIG_SUP_DEMUXER|CONFIG_SWSCALE_ALPHA) ' "deps/ffmpeg/$ffmpeg_build/config.h" "deps/ffmpeg/$ffmpeg_build/config_components.h"
  (cd "$root" && shasum -a 256 packages/playback/native/android/patches/*.patch \
    packages/playback/native/common/ffmpeg-dav1-tag.patch "${dest#"$root/"}"/*.so)
} | tee "$dest/BUILD.txt"
"$toolchain/bin/llvm-strings" "$dest/libmpv.so" | grep 'vp-egl-zero-flags-1'
