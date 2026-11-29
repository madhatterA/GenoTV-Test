#!/usr/bin/env python3
"""Run the C ABI harness against a packaged macOS app with an owned local fixture."""
import argparse
import json
import os
from pathlib import Path
import platform
import select
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="release .app containing the transport shim")
    args = parser.parse_args()
    if sys.platform != "darwin" or platform.machine() != "arm64":
        parser.error("this packaged macOS proof requires an arm64 macOS host")
    library = args.app.resolve() / "Contents/Frameworks/libtransport_lt_shim.dylib"
    if not library.is_file():
        parser.error(f"missing packaged shim: {library}")
    package = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix="transport-packaged-harness-") as directory:
        work = Path(directory)
        harness = work / "harness"
        command = [
            "/usr/bin/clang", "-arch", "arm64", "-mmacosx-version-min=12.0",
            f"-I{package / 'src/lt_shim'}", str(package / "tool/lt_shim_harness/main.c"),
            str(library), f"-Wl,-rpath,{library.parent}", "-o", str(harness),
        ]
        print(f"packaged_shim={library}", flush=True)
        subprocess.run(command, check=True, timeout=30)
        print("harness_build exit=0", flush=True)
        with tempfile.TemporaryFile(mode="w+") as errors:
            fixture = subprocess.Popen(
                [sys.executable, str(package / "tool/libtorrent_multifile_fixture.py")],
                stdout=subprocess.PIPE, stderr=errors, text=True,
            )
            try:
                if not select.select([fixture.stdout], [], [], 30)[0]:
                    raise TimeoutError("local tracker/peer fixture did not become ready within 30s")
                line = fixture.stdout.readline()
                if not line:
                    raise RuntimeError("local tracker/peer fixture exited before readiness")
                magnet = json.loads(line)["magnet"]
                print(f"fixture_ready pid={fixture.pid} magnet={magnet}", flush=True)
                cache = work / "cache"
                cache.mkdir()
                subprocess.run(
                    [str(harness), magnet, str(cache)], check=True, timeout=90,
                    env={**os.environ, "DYLD_PRINT_LIBRARIES": "1"},
                )
                print("packaged_harness exit=0", flush=True)
            finally:
                fixture.terminate()
                try:
                    fixture.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    fixture.kill()
                    fixture.wait(timeout=5)
                fixture.stdout.close()
                errors.seek(0)
                sys.stderr.write(errors.read())
                print(f"fixture_teardown exit={fixture.returncode}", flush=True)
                if fixture.returncode != 0:
                    raise RuntimeError(f"fixture teardown failed: {fixture.returncode}")


if __name__ == "__main__":
    main()
