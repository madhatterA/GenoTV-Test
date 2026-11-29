#!/usr/bin/env bash
# Run inside MSYS2 MINGW64; only build tools may come from its package manager.
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
cache=${LIBMPV_WINDOWS_CACHE:-/tmp/vp-libmpv-windows}/path-remapped-v1
rust_toolchain=nightly-2026-11-06
jobs=${LIBMPV_WINDOWS_JOBS:-8}
resume=${1:-}
[[ -z "$resume" || "$resume" = --resume ]]
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] && (( jobs <= 16 ))
export PATH=/mingw64/bin:/usr/bin:$PATH
mkdir -p "$cache/src" "$cache/prefix"
cache=$(cd "$cache" && pwd -P)
cache_win=$(cygpath -m "$cache")
prefix=$(cygpath -m "$cache/prefix")
if [[ "$resume" == --resume && ! -f "$cache/ffmpeg-config-portable" ]]; then
  echo 'No completed path-remapped FFmpeg build to resume; run without --resume first.' >&2
  exit 1
fi
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
export PKG_CONFIG_PATH="$PKG_CONFIG_LIBDIR"
file_remap="-fcanon-prefix-map -ffile-prefix-map=$cache_win=."
export CFLAGS="-O2 -std=gnu11 -Wno-error=incompatible-pointer-types $file_remap"
export CXXFLAGS="-O2 $file_remap"
export CPPFLAGS="-I$prefix/include"
export LDFLAGS="-L$prefix/lib -static-libgcc -static-libstdc++ -Wl,-Bstatic -lwinpthread -Wl,-Bdynamic"

# Cargo registry paths can enter libdovi's Rust panic diagnostics.
cargo_home=$(cygpath -u "${CARGO_HOME:-${USERPROFILE:-$HOME}/.cargo}")
rust_sysroot=$(rustc "+$rust_toolchain" --print sysroot)
rust_sysroot=$(cygpath -u "$rust_sysroot")
test -f "$rust_sysroot/lib/rustlib/src/rust/library/Cargo.toml"
rust_flags=${CARGO_ENCODED_RUSTFLAGS:-}
if [[ -z "$rust_flags" && -n "${RUSTFLAGS:-}" ]]; then
  read -r -a existing_rust_flags <<< "$RUSTFLAGS"
  printf -v rust_flags '%s\x1f' "${existing_rust_flags[@]}"
  rust_flags=${rust_flags%$'\x1f'}
fi
for dir in "$cache" "$cargo_home" "$rust_sysroot"; do
  for format in -u -m -w; do
    rust_flags+="${rust_flags:+$'\x1f'}--remap-path-prefix=$(cygpath "$format" "$dir")=."
  done
done
export CARGO_ENCODED_RUSTFLAGS="$rust_flags"

normalize_config_header() {
  local header=$1 line
  while IFS= read -r line; do
    case "$line" in
      '#define FFMPEG_CONFIGURATION '*|'#define CONFIGURATION '*)
        line=${line//"$cache_win"/<build-cache>}
        line=${line//"$cache"/<build-cache>}
        ;;
      '#define FFMPEG_DATADIR '*|'#define AVCONV_DATADIR '*|'#define MPV_CONFDIR '*)
        line=${line//"$prefix/"/}
        ;;
    esac
    printf '%s\n' "$line"
  done < "$header" > "$header.portable"
  mv "$header.portable" "$header"
}

fetch() {
  local name=$1 repo=$2 pin
  pin=$(awk -v n="$name" '$1==n {print $2}' "$root/packages/playback/native/windows/source-pins.txt")
  test -n "$pin"
  if [[ ! -f "$cache/src/$name/.vp-pin" ]]; then
    curl --fail --location --retry 2 --max-time 180 "https://codeload.github.com/$repo/tar.gz/$pin" -o "$cache/$name.tgz"
    mkdir -p "$cache/src/$name"
    tar --anchored --exclude="${repo##*/}-$pin/README" --exclude="${repo##*/}-$pin/test/relaxng/ambig_name-class.rng" -xzf "$cache/$name.tgz" --strip-components=1 -C "$cache/src/$name"
    printf '%s\n' "$pin" > "$cache/src/$name/.vp-pin"
  fi
  test "$(cat "$cache/src/$name/.vp-pin")" = "$pin"
}
fetch mbedtls Mbed-TLS/mbedtls
fetch freetype freetype/freetype
fetch fribidi fribidi/fribidi
fetch harfbuzz harfbuzz/harfbuzz
fetch libass libass/libass
fetch dav1d videolan/dav1d
fetch libxml2 GNOME/libxml2
fetch ffmpeg FFmpeg/FFmpeg
fetch mpv mpv-player/mpv
fetch zlib madler/zlib
fetch libplacebo haasn/libplacebo
fetch glad Dav1dde/glad
fetch jinja pallets/jinja
fetch markupsafe pallets/markupsafe
fetch vulkanheaders KhronosGroup/Vulkan-Headers
fetch fastfloat fastfloat/fast_float
fetch shaderc google/shaderc
fetch glslang KhronosGroup/glslang
fetch spirvheaders KhronosGroup/SPIRV-Headers
fetch spirvtools KhronosGroup/SPIRV-Tools
fetch spirvcross KhronosGroup/SPIRV-Cross
cd "$cache/src/mpv"
patch_file="$root/packages/playback/native/windows/mpv-wasapi-mmreg.patch"
if patch --dry-run -p1 < "$patch_file" >/dev/null 2>&1; then
  patch -p1 < "$patch_file"
else
  patch --dry-run -R -p1 < "$patch_file" >/dev/null
fi
# zlib from pinned source, static: libmpv must not import the MSYS zlib1.dll.
if [[ ! -s "$cache/prefix/lib/libz.a" ]]; then
  rm -rf "$cache/zlib" && cp -r "$cache/src/zlib" "$cache/zlib"
  (cd "$cache/zlib" && CHOST=x86_64-w64-mingw32 ./configure --static --prefix="$prefix" && make -j "$jobs" && make install)
fi
cd "$cache/src"
if [[ "$resume" != --resume ]]; then
cmake -S mbedtls -B "$cache/mbedtls" -G Ninja -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_BUILD_TYPE=Release -DENABLE_PROGRAMS=OFF -DENABLE_TESTING=OFF -DUSE_SHARED_MBEDTLS_LIBRARY=OFF
cmake --build "$cache/mbedtls" -j "$jobs"
cmake --install "$cache/mbedtls"
# fetch() drops README files; freetype's CPack step requires one.
[[ -f freetype/README ]] || : > freetype/README
cmake -S freetype -B "$cache/freetype" -G Ninja -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
cmake --build "$cache/freetype" -j "$jobs"
cmake --install "$cache/freetype"
meson setup --reconfigure "$cache/fribidi" fribidi --prefix="$prefix" --libdir=lib --default-library=static --buildtype=release -Ddocs=false -Dtests=false -Dbin=false
ninja -C "$cache/fribidi" -j "$jobs" install
meson setup --reconfigure "$cache/harfbuzz" harfbuzz --prefix="$prefix" --libdir=lib --default-library=static --buildtype=release -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dicu=disabled -Dfreetype=enabled -Dtests=disabled -Dutilities=disabled
ninja -C "$cache/harfbuzz" -j "$jobs" install
# The C-only mpv project needs the static C++ compiler runtime for HarfBuzz.
printf '\nLibs.private: -l:libstdc++.a -l:libwinpthread.a\n' >> "$cache/prefix/lib/pkgconfig/harfbuzz.pc"
iconv_sha=$(awk '$1=="libiconv" {print $2}' "$root/packages/playback/native/windows/source-pins.txt")
if [[ ! -f "$cache/libiconv-release.tgz" ]]; then
  curl --fail --location --retry 2 --max-time 180 https://ftp.gnu.org/gnu/libiconv/libiconv-1.17.tar.gz -o "$cache/libiconv-release.tgz"
fi
printf '%s  %s\n' "$iconv_sha" "$cache/libiconv-release.tgz" | sha256sum -c -
mkdir -p "$cache/src/libiconv-1.17"
tar -xzf "$cache/libiconv-release.tgz" --strip-components=1 -C "$cache/src/libiconv-1.17"
cd libiconv-1.17
./configure --prefix="$prefix" --disable-shared --enable-static --disable-nls
make -j "$jobs"
make install
cd ../libass
./autogen.sh
PKG_CONFIG="/mingw64/bin/pkg-config --static" ./configure --prefix="$prefix" --disable-shared --enable-static --disable-fontconfig --disable-libunibreak --enable-directwrite
make -j "$jobs"
make install
cd ..
meson setup --reconfigure "$cache/dav1d" dav1d --prefix="$prefix" --libdir=lib --default-library=static --buildtype=release -Denable_tools=false -Denable_tests=false
ninja -C "$cache/dav1d" -j "$jobs" install
cmake -S libxml2 -B "$cache/libxml2" -G Ninja -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_SYSCONFDIR=/etc -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DLIBXML2_WITH_PYTHON=OFF -DLIBXML2_WITH_PROGRAMS=OFF -DLIBXML2_WITH_TESTS=OFF -DLIBXML2_WITH_ZLIB=OFF -DLIBXML2_WITH_LZMA=OFF -DLIBXML2_WITH_ICONV=OFF
cmake --build "$cache/libxml2" -j "$jobs"
cmake --install "$cache/libxml2"
fi
# Full engine extras (owner 2026-11-06): DVD (dvdcss/dvdread/dvdnav), Blu-ray, lcms2, libdovi and uchardet,
# static into the same prefix so they link into libplacebo/libmpv.
if [[ ! -s "$cache/prefix/lib/libdovi.a" ]]; then
  cat > "$cache/native.ini" <<INI
[binaries]
c = 'gcc'
cpp = 'g++'
ar = 'ar'
strip = 'strip'
windres = 'windres'
pkg-config = 'pkg-config'
[built-in options]
c_args = ['-fcanon-prefix-map', '-ffile-prefix-map=$cache_win=.']
cpp_args = ['-fcanon-prefix-map', '-ffile-prefix-map=$cache_win=.']
[host_machine]
system = 'windows'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
INI
  RUSTUP_TOOLCHAIN="$rust_toolchain" ENGINE_EXTRAS_CACHE="$cache/extras" \
    bash "$root/packages/playback/tool/build_engine_extras.sh" windows \
    "$(cygpath -m "$cache/native.ini")" "$prefix" x86_64-pc-windows-gnu
fi
uchardet_pin=$(awk '$1=="uchardet" {print $2}' "$root/packages/playback/native/windows/source-pins.txt")
if [[ ! -d "$cache/src/uchardet/.git" ]]; then
  git init -q "$cache/src/uchardet"
  git -C "$cache/src/uchardet" fetch -q --depth 1 https://gitlab.freedesktop.org/uchardet/uchardet.git "$uchardet_pin"
  git -C "$cache/src/uchardet" checkout -q --detach FETCH_HEAD
fi
test "$(git -C "$cache/src/uchardet" rev-parse HEAD)" = "$uchardet_pin"
if [[ ! -s "$cache/prefix/lib/libuchardet.a" ]]; then
  cmake -S "$cache/src/uchardet" -B "$cache/uchardet" -G Ninja -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_BINARY=OFF
  cmake --build "$cache/uchardet" -j "$jobs"
  cmake --install "$cache/uchardet"
fi
# uchardet's .pc asks for the DLL C++ runtime; libmpv links the static one (a mix fails to link).
sed -i -E 's/-lstdc\+\+( |$)/-l:libstdc++.a\1/g' "$cache/prefix/lib/pkgconfig/uchardet.pc"
# gpu-next + d3d11 (mpv's d3d11 context + libplacebo's pl_d3d11 wrap): shaderc, SPIRV-Cross and
# libplacebo from pinned source, all static so libmpv stays one DLL. Hand-written .pc files
# expose the static archives under the names mpv/libplacebo look up (shaderc, spirv-cross-c-shared).
if [[ ! -s "$cache/prefix/lib/libplacebo.a" ]]; then
  cd "$cache/src"
  for sub in glad jinja markupsafe fastfloat; do
    d=$sub; [[ $sub = fastfloat ]] && d=fast_float
    rm -rf "libplacebo/3rdparty/$d" && cp -r "$sub" "libplacebo/3rdparty/$d"
  done
  rm -rf libplacebo/3rdparty/Vulkan-Headers && cp -r vulkanheaders libplacebo/3rdparty/Vulkan-Headers
  for sub in glslang:glslang spirvtools:spirv-tools spirvheaders:spirv-headers; do
    rm -rf "shaderc/third_party/${sub#*:}" && cp -r "${sub%%:*}" "shaderc/third_party/${sub#*:}"
  done
  cmake -S spirvcross -B "$cache/spirvcross" -G Ninja -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_BUILD_TYPE=Release -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_STATIC=ON -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF -DSPIRV_CROSS_ENABLE_GLSL=ON -DSPIRV_CROSS_ENABLE_HLSL=ON -DSPIRV_CROSS_ENABLE_MSL=OFF -DSPIRV_CROSS_ENABLE_CPP=OFF -DSPIRV_CROSS_ENABLE_REFLECT=OFF -DSPIRV_CROSS_ENABLE_C_API=ON -DSPIRV_CROSS_ENABLE_UTIL=ON
  cmake --build "$cache/spirvcross" -j "$jobs"
  cmake --install "$cache/spirvcross"
  cat > "$cache/prefix/lib/pkgconfig/spirv-cross-c-shared.pc" <<PC
prefix=$prefix
Name: spirv-cross-c-shared
Description: SPIRV-Cross C API, static archives
Version: 0.64.0
Cflags: -I$prefix/include/spirv_cross
Libs: -L$prefix/lib -lspirv-cross-c -lspirv-cross-hlsl -lspirv-cross-glsl -lspirv-cross-core -l:libstdc++.a
PC
  cmake -S shaderc -B "$cache/shaderc" -G Ninja -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_BUILD_TYPE=Release -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DSHADERC_SKIP_COPYRIGHT_CHECK=ON -DSHADERC_ENABLE_WERROR_COMPILE=OFF -DSPIRV_SKIP_TESTS=ON -DSPIRV_SKIP_EXECUTABLES=ON -DENABLE_GLSLANG_BINARIES=OFF -DSKIP_GLSLANG_INSTALL=ON -DSKIP_SPIRV_TOOLS_INSTALL=ON -DSKIP_GOOGLETEST_INSTALL=ON -DCMAKE_CXX_FLAGS="$CXXFLAGS -include cstdint"
  cmake --build "$cache/shaderc" -j "$jobs" --target shaderc_combined
  mkdir -p "$cache/prefix/include/shaderc"
  cp "$cache/shaderc/libshaderc/libshaderc_combined.a" "$cache/prefix/lib/"
  cp shaderc/libshaderc/include/shaderc/*.h "$cache/prefix/include/shaderc/"
  cat > "$cache/prefix/lib/pkgconfig/shaderc.pc" <<PC
prefix=$prefix
Name: shaderc
Description: shaderc combined static archive
Version: 2024.4
Cflags: -I$prefix/include
Libs: -L$prefix/lib -lshaderc_combined -l:libstdc++.a
PC
  meson setup --reconfigure "$cache/libplacebo" libplacebo --prefix="$prefix" --libdir=lib --default-library=static --buildtype=release -Dvulkan=disabled -Dopengl=disabled -Dd3d11=enabled -Dglslang=disabled -Dshaderc=enabled -Dlcms=enabled -Dlibdovi=enabled -Dunwind=disabled -Ddemos=false -Dtests=false -Dxxhash=disabled
  ninja -C "$cache/libplacebo" -j "$jobs" install
fi
cd "$cache/src/ffmpeg"
patch_file="$root/packages/playback/native/windows/ffmpeg-binutils-shifts.patch"
if patch --dry-run -p1 < "$patch_file" >/dev/null 2>&1; then
  patch -p1 < "$patch_file"
else
  patch --dry-run -R -p1 < "$patch_file" >/dev/null
fi
patch_file="$root/packages/playback/native/common/ffmpeg-dav1-tag.patch"
if patch --dry-run -p1 < "$patch_file" >/dev/null 2>&1; then
  patch -p1 < "$patch_file"
else
  patch --dry-run -R -p1 < "$patch_file" >/dev/null
fi
# Keep all built-in decoders/demuxers/HW acceleration and filters, plus AC3.
# Disable autodetection so tool-installation libraries never enter the engine.
if [[ "$resume" != --resume ]]; then
rm -f "$cache/ffmpeg-config-portable"
./configure --prefix="$prefix" --target-os=mingw32 --arch=x86_64 --disable-autodetect --pkg-config-flags=--static --disable-shared --enable-static --disable-doc --disable-debug --disable-ffplay --disable-ffprobe --enable-ffmpeg --enable-version3 --enable-gpl --enable-nonfree --enable-mbedtls --enable-libdav1d --enable-libxml2 --enable-d3d11va --enable-dxva2 --extra-cflags="$CPPFLAGS $CFLAGS" --extra-ldflags="$LDFLAGS"
normalize_config_header config.h
make -j "$jobs"
touch "$cache/ffmpeg-config-portable"
fi
if [[ "$resume" != --resume || ! -s "$cache/prefix/lib/libavfilter.a" ]]; then
  make install
fi
# GCC's atomics runtime is part of the compiler; link its static archive.
sed -i 's/-latomic/-l:libatomic.a/g' "$cache/prefix/lib/pkgconfig/"lib*.pc
test -s "$cache/prefix/lib/libiconv.a"
iconv_sha=$(awk '$1=="libiconv" {print $2}' "$root/packages/playback/native/windows/source-pins.txt")
printf '%s  %s\n' "$iconv_sha" "$cache/libiconv-release.tgz" | sha256sum -c -
cd ../mpv
printf '%s\n' '0.36.0-vp-windows-audio-1' > VERSION
# mpv's pkg-config dependencies must include each static library's private links.
pkg_config_native=$(cygpath -w "$(command -v pkg-config)")
printf '@"%s" --static %%*\r\n' "$pkg_config_native" > "$cache/pkg-config-static.bat"
export PKG_CONFIG="$(cygpath -m "$cache/pkg-config-static.bat")"
# mpv 0.36 relies on `union m_option_value val = {0}` zeroing the whole union; GCC 15+ only zeroes the first member.
mkdir -p "$cache/include/angle"
cp -R "$root/packages/media_kit_libs_windows_video/windows/angle_headers/." "$cache/include/angle/"
export CFLAGS="$CFLAGS -fzero-init-padding-bits=unions -I$cache_win/include/angle"
rm -rf "$cache/mpv"
meson setup "$cache/mpv" . --prefix="$prefix" --libdir=lib --buildtype=release --default-library=shared -Dlibmpv=true -Dcplayer=false -Dgpl=true -Diconv=enabled -Duchardet=enabled -Dlcms2=enabled -Dlibbluray=enabled -Ddvdnav=enabled -Dlua=disabled -Dlibplacebo=enabled -Dshaderc=enabled -Dspirv-cross=enabled -Dvulkan=disabled -Dwasapi=enabled -Dd3d11=enabled -Dgl=enabled -Dgl-win32=enabled -Dplain-gl=enabled -Degl-angle=enabled -Degl-angle-win32=enabled -Degl-angle-lib=disabled -Dd3d-hwaccel=enabled -Dd3d9-hwaccel=enabled -Dtests=false
normalize_config_header "$cache/mpv/config.h"
ninja -C "$cache/mpv" -j "$jobs"
stage=$(mktemp -d "$cache/stage.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
strip --strip-debug -o "$stage/libmpv-2.dll" "$cache/mpv/libmpv-2.dll"
python3 "$root/packages/playback/tool/check_windows_libmpv.py" \
  --scrub-mingw-tls-source-path "$stage/libmpv-2.dll"
cp "$cache/mpv/libmpv.dll.a" "$stage/"
{
  echo 'Windows x86_64 source-built libmpv; vp-windows-audio-1'
  cat "$root/packages/playback/native/windows/source-pins.txt"
  (cd "$root/packages/playback/native/windows" && sha256sum ./*.patch)
  (cd "$cache" && sha256sum ./*.tgz)
  (cd "$stage" && sha256sum libmpv-2.dll libmpv.dll.a)
  gcc --version
  rustc "+$rust_toolchain" --version
  nasm -v
  cat "$cache/mpv/config.h"
  "$cache/prefix/bin/ffmpeg.exe" -version
  "$cache/prefix/bin/ffmpeg.exe" -filters
  "$cache/prefix/bin/ffmpeg.exe" -encoders
  objdump -p "$stage/libmpv-2.dll" | grep 'DLL Name'
} > "$stage/BUILD.txt" 2>&1
if grep -qi 'DLL Name: zlib1' "$stage/BUILD.txt"; then echo 'libmpv imports zlib1.dll' >&2; exit 1; fi
python3 "$root/packages/playback/tool/check_windows_libmpv.py" \
  --build-root "$cache" --build-root "$root" --build-root "$cargo_home" \
  --check-build-paths "$stage/libmpv-2.dll" "$stage/libmpv.dll.a" "$stage/BUILD.txt" "$cache/src/mpv/libmpv/"*.h
# A tiny real encode exercises the filters and encoder, without an audio override.
"$cache/prefix/bin/ffmpeg.exe" -y -f lavfi -i 'sine=duration=0.1:sample_rate=48000' -af 'pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0,aformat=sample_fmts=fltp,aresample=48000' -c:a ac3 "$cache/ac3-selfcheck.ac3"
test -s "$cache/ac3-selfcheck.ac3"
dest="$root/packages/media_kit_libs_windows_video/windows/libmpv"
mkdir -p "$dest/include"
cp "$stage/"{libmpv-2.dll,libmpv.dll.a,BUILD.txt} "$dest/"
cp "$cache/src/mpv/libmpv/"*.h "$dest/include/"
