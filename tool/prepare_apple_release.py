#!/usr/bin/env python3
"""Remove Xcode build paths from Mach-O debug maps before distribution signing."""

import argparse
import pathlib
import subprocess

from audit_release_artifact import environment_markers, safe_package_entry_name


def prepare_apple_app(bundle: pathlib.Path) -> int:
    markers = environment_markers()
    count = 0
    for binary in bundle.rglob("*"):
        if binary.is_symlink() or not binary.is_file():
            continue
        with binary.open("rb") as stream:
            magic = stream.read(4)
        if magic not in {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}:
            continue
        symbols = subprocess.check_output(["xcrun", "nm", "-ap", str(binary)], stderr=subprocess.DEVNULL)
        if not any(b" OSO " in line and any(marker in line for marker in markers)
                   for line in symbols.splitlines()):
            continue

        name = safe_package_entry_name(binary.relative_to(bundle).as_posix(), markers)
        display = subprocess.run(["codesign", "-dv", str(binary)], capture_output=True)
        if display.returncode == 0 and b"Signature=adhoc" not in display.stderr:
            raise RuntimeError(f"Distribution-signed binary cannot be prepared again: {name}")
        for command in (["xcrun", "strip", "-S", str(binary)], ["codesign", "--force", "--sign", "-", str(binary)]):
            if subprocess.run(command, capture_output=True).returncode:
                raise RuntimeError(f"Apple debug-map preparation failed: {name}")
        print(f"Removed Xcode debug-map paths: {name}")
        count += 1
    return count


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=pathlib.Path)
    args = parser.parse_args()
    if not args.bundle.is_dir():
        parser.error("app bundle does not exist")
    print(f"Apple debug-map preparation: {prepare_apple_app(args.bundle)} binaries")
