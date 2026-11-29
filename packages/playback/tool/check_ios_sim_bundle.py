#!/usr/bin/env python3
"""Fail if the simulator engine or preserved upstream slices are mispackaged."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[3]
PLUGIN = ROOT / 'packages/media_kit_libs_ios_video/ios'
BUNDLE = ROOT / 'app/build/ios/iphonesimulator/Runner.app'


def output(*command):
    return subprocess.check_output(command, text=True, timeout=10)


def main():
    archive = PLUGIN / '.cache/upstream-v0.6.0.tar.gz'
    assert hashlib.sha256(archive.read_bytes()).hexdigest() == (
        'a95bc18508af26136b8a408341c05b5585d644ec013f00ac07db09d2e28d36ae')
    preserved = 0
    device_hash = None
    with tarfile.open(archive) as original:
        for member in original.getmembers():
            if not member.isfile():
                continue
            relative = Path(*Path(member.name).parts[1:])
            if relative.parts[0] in ('Mpv.xcframework', 'Avfilter.xcframework') and (
                len(relative.parts) == 2 or 'simulator' in relative.parts[1]):
                continue
            expected = original.extractfile(member).read()
            actual = (PLUGIN / 'Frameworks' / relative).read_bytes()
            assert actual == expected, f'Changed upstream slice: {relative}'
            preserved += 1
            if str(relative) == 'Mpv.xcframework/ios-arm64/Mpv.framework/Mpv':
                device_hash = hashlib.sha256(actual).hexdigest()
    assert device_hash is not None
    binaries = list(BUNDLE.rglob('Mpv.framework/Mpv'))
    assert len(binaries) == 1, binaries
    assert not list(BUNDLE.rglob('libmpv*.dylib'))
    packaged = PLUGIN / 'Frameworks/Mpv.xcframework/ios-arm64-simulator/Mpv.framework/Mpv'
    app = binaries[0]
    configuration = next(line for line in output('strings', str(app)).splitlines()
                         if '-Daudiounit=enabled' in line)
    assert '-Dios-gl=enabled' in configuration  # VideoToolbox GL interop, as on device
    uuid = lambda p: re.search(r'UUID: (\S+)', output('dwarfdump', '--uuid', str(p)))[1]
    assert uuid(app) == uuid(packaged), 'App must embed our compiled simulator binary'
    linkage = output('otool', '-L', str(app))
    assert '/opt/homebrew' not in linkage and '/tmp/' not in linkage, linkage
    platform = output('xcrun', 'vtool', '-show-build', str(app))
    assert 'IOSSIMULATOR' in platform, platform
    print(json.dumps({'checksPassed': 3, 'failed': 0, 'skipped': 0,
                      'preservedUpstreamFiles': preserved,
                      'deviceMpvSHA256': device_hash, 'appMpvCount': len(binaries),
                      'sourceAndAppUUID': uuid(app), 'configuration': configuration,
                      'linkage': linkage, 'platform': platform}, indent=2))


if __name__ == '__main__':
    main()
