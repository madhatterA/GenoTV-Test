#!/usr/bin/env python3
"""Fail closed on missing, mismatched or non-x64 source-built engine assets."""
import argparse
import hashlib
import re
import struct
from pathlib import Path


MACHINE_PATH = re.compile(
    rb"(?<![a-z0-9:/])[a-z]:/+[a-z0-9_. -]+/[a-z0-9_.]"
    rb"|(?<![a-z0-9:/])/(?:users|home|volumes|tmp|private/(?:tmp|var)|var/(?:folders|tmp))/[a-z0-9_.]",
)
# A UNC path is a complete NUL-terminated path string. Requiring the terminator avoids
# classifying path-shaped bytes inside libiconv's large printable lookup table.
UNC_PATH = re.compile(
    rb"(?<!\\)\\\\[a-z][a-z0-9_.-]*(?:\\[a-z0-9_.$-]+)+(?=\x00|\s|[\x22\x27<>,;])", re.I
)
WIDE_TEXT = re.compile(rb'(?:(?:[\x09-\x0d]|[ -~])\x00){6,}')
MINGW_TLS_SOURCE_PATH = re.compile(
    rb'(?<![a-z0-9:/])[a-z]:/+[a-z0-9_. -]+(?:/[a-z0-9_. -]+)*/crt/tls_atexit\.c(?=\x00)',
    re.I,
)


def scrub_mingw_tls_source_path(artifact):
    data = artifact.read_bytes()
    candidates = [
        match for match in MINGW_TLS_SOURCE_PATH.finditer(data)
        if b'mingw' in match[0].lower()
    ]
    if len(candidates) > 1:
        raise SystemExit('Multiple MinGW TLS CRT source paths; refusing to stage')
    if not candidates:
        return
    match = candidates[0]
    replacement = b'mingw-runtime/crt/tls_atexit.c'
    if len(replacement) > len(match[0]):
        raise SystemExit('CRT path replacement does not fit; refusing to stage')
    padded = replacement + bytes(len(match[0]) - len(replacement))
    patched = data[:match.start()] + padded + data[match.end():]
    if MINGW_TLS_SOURCE_PATH.search(patched):
        raise SystemExit('CRT source path remains; refusing to stage')
    artifact.write_bytes(patched)


def check_build_paths(artifact, roots=()):
    data = artifact.read_bytes()
    prefixes = tuple(root.encode().lower().replace(b'\\', b'/').rstrip(b'/') + b'/'
                     for root in roots if root)

    def has_machine_path(text):
        normalized = text.lower().replace(b'\\', b'/')
        return (MACHINE_PATH.search(normalized) or UNC_PATH.search(text)
                or any(root in normalized for root in prefixes))

    wide_runs = WIDE_TEXT.finditer(data)
    wide_path = any(
        has_machine_path(match[0][::2] + (
            b'\x00' if data[match.end():match.end() + 2] == b'\x00\x00' else b''
        ))
        for match in wide_runs
    )
    if has_machine_path(data) or wide_path:
        raise SystemExit(f'Build-machine path found in {artifact.name}; refusing to stage')


def self_test():
    from tempfile import TemporaryDirectory

    def check_bytes(data, should_fail):
        with TemporaryDirectory() as directory:
            fixture = Path(directory) / 'fixture.bin'
            fixture.write_bytes(data)
            try:
                check_build_paths(fixture)
            except SystemExit:
                assert should_fail
            else:
                assert not should_fail

    unc_path = (
        bytes((92, 92)) + b'buildbox' + bytes((92,)) + b'share'
        + bytes((92,)) + b'asset.bin'
    )
    check_bytes(b'prefix' + unc_path + b'\x00', True)
    check_bytes(b'UNC path: "' + unc_path + b'"\n', True)
    check_bytes(b'prefix' + unc_path + b'X' * 256, False)
    check_bytes((unc_path.decode('ascii') + '\n').encode('utf-16le'), True)
    check_bytes((unc_path.decode('ascii') + 'suffix').encode('utf-16le'), False)

    with TemporaryDirectory() as directory:
        fixture = Path(directory) / 'fixture.bin'
        clean = b'clean binary\x00'
        fixture.write_bytes(clean)
        scrub_mingw_tls_source_path(fixture)
        assert fixture.read_bytes() == clean

        original = b'prefix\x00C:/msys64/mingw64/src/mingw-w64-crt/crt/tls_atexit.c\x00suffix'
        fixture.write_bytes(original)
        scrub_mingw_tls_source_path(fixture)
        result = fixture.read_bytes()
        assert len(result) == len(original)
        assert b'mingw-runtime/crt/tls_atexit.c\x00' in result
        assert b'C:/msys64/mingw64/src/mingw-w64-crt/crt/tls_atexit.c' not in result
        assert result.endswith(b'suffix')
    print('PASS: UNC text/binary gate and MinGW CRT scrub fixtures')


def check():
    root = Path(__file__).resolve().parents[3]
    bundle = root / 'packages/media_kit_libs_windows_video/windows/libmpv'
    manifest = (bundle / 'BUILD.txt').read_text()
    pins = root / 'packages/playback/native/windows/source-pins.txt'
    for pin in pins.read_text().splitlines():
        assert re.fullmatch(r'[a-z0-9]+ (?:[0-9a-f]{40}|[0-9a-f]{64})', pin), pin
        assert pin in manifest, f'Missing source identity: {pin}'
    for name in ('libmpv-2.dll', 'libmpv.dll.a'):
        artifact = bundle / name
        check_build_paths(artifact)
        content = artifact.read_bytes()
        assert len(content) > 1024, f'Truncated {name}'
        assert hashlib.sha256(content).hexdigest() in manifest, name
    dll = (bundle / 'libmpv-2.dll').read_bytes()
    assert dll[:2] == b'MZ', 'Not a PE binary'
    offset = struct.unpack_from('<I', dll, 0x3c)[0]
    assert dll[offset:offset + 4] == b'PE\0\0', 'Invalid PE header'
    assert struct.unpack_from('<H', dll, offset + 4)[0] == 0x8664, 'Not x86_64'
    assert b'vp-windows-audio-1' in dll, 'Missing source-build identity'
    for feature in ('libplacebo', 'd3d11', 'shaderc', 'spirv-cross'):
        assert re.search(rf'FULLCONFIG.*\b{feature}\b', manifest), f'Missing {feature}'
    assert (bundle / 'include/client.h').is_file(), 'Missing public API'
    for name in ('pan', 'aformat', 'aresample'):
        assert re.search(rf'^\s*[.A-Z]{{3}}\s+{name}\s', manifest, re.M), name
    assert re.search(r'^\s*A[.A-Z]{5}\s+ac3\s', manifest, re.M), 'Missing AC3 encoder'
    imports = re.findall(r'DLL Name:\s*(\S+)', manifest)
    assert imports, 'Missing DLL import inventory'
    system = {
        'advapi32.dll', 'avrt.dll', 'bcrypt.dll', 'bcryptprimitives.dll', 'comdlg32.dll',
        'd3d11.dll', 'd3d9.dll', 'd3dcompiler_47.dll', 'dbghelp.dll',
        'dwmapi.dll', 'dxgi.dll', 'dxva2.dll', 'gdi32.dll', 'imm32.dll',
        'kernel32.dll', 'ksuser.dll', 'msvcrt.dll', 'ntdll.dll',
        'ole32.dll', 'oleaut32.dll', 'opengl32.dll', 'secur32.dll',
        'setupapi.dll', 'shell32.dll', 'shlwapi.dll', 'ucrtbase.dll',
        'user32.dll', 'userenv.dll', 'uuid.dll', 'uxtheme.dll', 'avicap32.dll', 'version.dll', 'winmm.dll', 'ws2_32.dll',
    }
    assert all(name.lower() in system or name.lower().startswith(
        ('api-ms-win-', 'ext-ms-win-')) for name in imports), imports
    print('PASS: source identities, artifact hashes, Windows x64 DLL and audio features')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build-root', action='append', default=[])
    parser.add_argument('--check-build-paths', nargs='+', type=Path)
    parser.add_argument('--scrub-mingw-tls-source-path', type=Path)
    parser.add_argument('--self-test', action='store_true')
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.scrub_mingw_tls_source_path:
        scrub_mingw_tls_source_path(args.scrub_mingw_tls_source_path)
    elif args.check_build_paths:
        for path in args.check_build_paths:
            check_build_paths(path, args.build_root)
    else:
        check()
