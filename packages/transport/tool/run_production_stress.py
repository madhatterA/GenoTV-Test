#!/usr/bin/env python3
"""Run isolated production torrent E2E processes with bounded teardown."""

from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile


def main() -> int:
    count = int(sys.argv[1]) if len(sys.argv) > 1 else 10
    out_dir = pathlib.Path(tempfile.mkdtemp(prefix="transport-prod-loop-"))
    command = ["flutter", "test", "--concurrency=1", "test/stream_source_torrent_e2e_test.dart"]
    for index in range(1, count + 1):
        log_path = out_dir / f"run-{index}.log"
        print(f"RUN {index} START ({out_dir})", flush=True)
        try:
            result = subprocess.run(command, text=True, capture_output=True, timeout=90)
        except subprocess.TimeoutExpired as exc:
            log_path.write_text((exc.stdout or "") + (exc.stderr or ""))
            print(f"RUN {index} TIMEOUT (log: {log_path})", flush=True)
            return 124
        log_path.write_text(result.stdout + result.stderr)
        print(f"RUN {index} RC {result.returncode} (log: {log_path})", flush=True)
        print("\n".join((result.stdout + result.stderr).splitlines()[-25:]), flush=True)
        if result.returncode:
            return result.returncode
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
