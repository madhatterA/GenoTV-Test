# Build the libtorrent shim on macOS

The arm64 shim targets macOS 12.0. Homebrew can supply build tools.

## Source/dependency pins

| Dependency | Pinned source | Components built |
| --- | --- | --- |
| libtorrent2.1.1 | `https://github.com/arvidn/libtorrent.git`, commit `56ae8caba38bf154ffc210403cb23f91d0ecaa49` | static torrent-rasterbar; DHT and encryption enabled; WebTorrent disabled |
| try_signal | libtorrent submodule, commit `105cce59972f925a33aa6b1c3109e4cd3caf583d` | included in static torrent-rasterbar |
| Boost1.92.0 | `https://archives.boost.io/release/1.92.0/source/boost_1_92_0.tar.bz2`, SHA256 `5c1d40cb8e19adbf740a4ec2da35b3e58f3f5804b1dce44deb53df72193cbc6c` | headers only (`Boost::headers`), no compiled Boost components |
| OpenSSL3.6.4 | `https://codeload.github.com/openssl/openssl/tar.gz/d3c1b1169b3569ff3069e5b399f47b2b28e03d79`, SHA256 `f4e3080732a86b21e2220cf31c3c60026e923d6193bf371ba872e71fb13bb7c7` | static libssl/libcrypto; no shared libraries/tests/modules/DSO |

## Native build wiring

`macos/transport.podspec` runs `tool/build_libtorrent_macos.sh` before compile, declares source/CMake/script inputs and the shim output, and embeds only `libs/libtransport_lt_shim.dylib`. The prebuilt-only SwiftPM manifest/XCFramework and obsolete sibling libtorrent/OpenSSL dylibs have been removed. Flutter uses CocoaPods for this plugin; unrelated plugins can continue using SwiftPM.

`tool/macos_deps/CMakeLists.txt` uses CMake ExternalProject to download/hash-check Boost and OpenSSL, clone the exact libtorrent commit/submodule, run OpenSSL's supported Configure/make through CMake, and build/install libtorrent through CMake. OpenSSL does not provide an upstream CMake build. All linked C/C++ code is source-built for arm64, deployment12.0; Apple system libraries/frameworks and C++ runtime remain platform dependencies. The script then builds the existing shim CMake target against that private static prefix, signs the resulting self-contained image, and checks the complete C ABI. Homebrew library prefixes are excluded from CMake discovery; dependency headers and archives are explicitly selected from the source build.

The standalone shim's rpath-removal step is now limited to shared libtorrent imports; a static libtorrent does not introduce the dependency rpath to remove.

OpenSSL's generated makefiles cannot escape spaces in their source/build path. The script keeps a space-free CMake/Ninja build cache under `/tmp/transport-macos-native-<uid>/`. Its dependency key hashes the canonical checkout path, architecture, compiler/SDK/build-tool identities, build flags, build script and pinned dependency CMake file. A separate shim key hashes its CMake/source/header and ABI-check script, so shim changes reuse the pinned dependency archives. Every invocation still configures/builds through CMake/Ninja and runs packaging/ABI/dependency checks; unchanged inputs produce `ninja: no work to do.`, while touched shim inputs rebuild normally. No success stamp or timer bypasses compilation. Removing the cache (or OS temporary-directory cleanup) causes a fresh source build. The existing build-directory argument remains accepted for pod callers; native builds use the keyed cache for both spaced and unspaced paths.

## Rebuild

Build tools: Xcode/Apple clang, CMake>=3.24, Ninja, make, Perl and Git; network access for pinned source downloads. Homebrew can install CMake/Ninja, but no Homebrew headers or libraries are used.

```sh
bash packages/transport/tool/build_libtorrent_macos.sh /tmp/transport-macos-source
cd app
flutter build macos --release -v
```
