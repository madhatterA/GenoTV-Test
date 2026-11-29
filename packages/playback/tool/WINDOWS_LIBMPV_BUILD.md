# Windows libmpv

Run from an MSYS2 MINGW64 shell, bounded:

```sh
timeout -k 10 7200 bash packages/playback/tool/build_libmpv_windows.sh
```

Tools: GCC/MinGW-w64, NASM, CMake, Meson, Ninja, pkg-config, autotools,
curl, tar, patch, make, Python 3, and rustup with cargo-c. Prepare the pinned Rust
toolchain and standard-library sources with `rustup toolchain install nightly-2026-11-06 --component rust-src`.
Package managers supply these tools only. Every linked
engine dependency is built from the exact source commits recorded in
`native/windows/source-pins.txt`, matching the Android recipe's versions. GNU libiconv1.17 is additionally
built from its official release-source archive pinned by SHA256 in the same file.
No FFmpeg, font or TLS libraries from the tool installation are linked.

For an interrupted build where all dependencies and FFmpeg have finished
compiling, `--resume` verifies the cached source pins, installs FFmpeg, and
builds/packages mpv without repeating dependency compilation/configuration.
It fails if the source-built static iconv archive is absent. The default
command builds every dependency from source.

The cache defaults to `/tmp/vp-libmpv-windows/path-remapped-v1`. Set
`LIBMPV_WINDOWS_CACHE` in MSYS path syntax to change its parent. Start the first
build without `--resume` so older unremapped objects are never reused. `LIBMPV_WINDOWS_JOBS` defaults
to eight and is limited to sixteen. FFmpeg retains its built-in codecs,
demuxers, filters, D3D11VA/DXVA2 hardware acceleration, and the AC3 encoder.
mpv retains WASAPI, native OpenGL, libmpv's plain OpenGL render API,
and D3D11/DXVA2 ANGLE hardware-decoding interop. Only pinned EGL/KHR
header declarations are used at compile time; ANGLE is loaded dynamically.
The app rendering boundary is `VideoOutput::VideoOutput` in
`packages/media_kit_video/windows/video_output.cc`: it calls
`mpv_render_context_create` with `MPV_RENDER_API_TYPE_OPENGL` and ANGLE's
`eglGetProcAddress`. Since ch04 p07 mpv is also built with `d3d11`, `libplacebo`
(gpu-next) and their shader toolchain: shaderc, SPIRV-Cross (with glslang, SPIRV-Tools,
SPIRV-Headers) and libplacebo itself (Direct3D 11 only; Vulkan/OpenGL off), all from the pinned
commits in `source-pins.txt`, built static into the one DLL via hand-written `shaderc.pc` /
`spirv-cross-c-shared.pc`. libplacebo's Meson submodules (glad, jinja, markupsafe,
Vulkan-Headers, fast_float) and shaderc's third_party deps are fetched by pin and copied in.
The native video surface (`packages/video_surface/windows`) uses it: `vo=gpu-next`,
`gpu-api=d3d11`, zero-copy `hwdec=d3d11va`, PQ swapchain when the monitor is HDR.
The `plain-gl`/`egl-angle` render API stays for the Flutter-texture fallback.

The runtime version suffix is `vp-windows-audio-1`.
The exact upstream FFmpeg compatibility patch
[effadce6](https://github.com/FFmpeg/FFmpeg/commit/effadce6c756247ea8bae32dc13bb3e6f464f0eb)
clips inline x86 shift constants for binutils ≥2.41; no assembler/codec is disabled.
Its SHA256 is recorded alongside the source and artifact hashes.

The local `media_kit_libs_windows_video` override retains the upstream plugin
API and pinned ANGLE packaging, replacing only its libmpv archive download.
ANGLE is the existing companion renderer; the local plugin keeps its
upstream packaging, following the Android/iOS override precedent.
The source-built DLL, import archive and public headers are copied to the
upstream CMake location used by `media_kit_video`. Missing outputs fail the
build instead of falling back to a prebuilt download.

`windows/libmpv/BUILD.txt` records source pins, source-archive, compatibility-patch and artifact
SHA256s, compiler versions, mpv feature configuration, FFmpeg configuration/filter/encoder lists, and DLL imports. The
recipe also performs a 0.1-second PCM → pan/aformat/aresample → AC3 encode.
The compiler maps local source paths to relative paths, including Rust's standard
library, rebuilt from source for libdovi. The recipe removes install and cache
locations from generated compile metadata and checks the DLL, import archive,
manifest, and public headers for build-machine paths before copying any output.
Only that build-time check launches FFmpeg; the application remains one
process and ships only the engine DLL.

Context7: `/mpv-player/mpv`, queried 2026-10-09. Upstream
[compile-windows.md](https://github.com/mpv-player/mpv/blob/master/DOCS/compile-windows.md)
documents `-Dlibmpv=true -Ddefault_library=shared` and `ninja -C build
libmpv-2.dll`, and notes static subproject linkage when producing libmpv.
FFmpeg requires LGPLv3 (`--enable-version3`) because the pinned mbedTLS is
version 3; GPL remains disabled (`gpl=false`). Distribute dependency notices
and source as required.
