"""Real fatal-signal proofs; temporary binaries and records are always removed."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import unittest


class NativeCrashCaptureTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="vp-native-crash-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        header = Path(__file__).resolve().parents[1] / "native/crash_capture.h"
        source = self.root / "proof.c"
        source.write_text(f'''#include "{header}"
#include <string.h>
int main(int argc, char **argv) {{
  if (argc != 3) return 99;
  int result = vp_crash_install(argv[1]);
  if (result) return result;
  if (!strcmp(argv[2], "loser")) {{
    const char record[] = "complete winning record\\n";
    if (pwrite(vp_fd, record, sizeof(record) - 1, 0) != sizeof(record) - 1) return 98;
    atomic_flag_test_and_set_explicit(&vp_recording, memory_order_relaxed);
    vp_crash_abort();
  }}
  if (!strcmp(argv[2], "abort")) vp_crash_abort();
  if (!strcmp(argv[2], "segv")) *((volatile int *)0) = 1;
  vp_crash_uninstall();
  return 0;
}}
''')
        self.binary = self.root / ("vp_crash_" + self.root.name)
        reports = Path.home() / "Library/Logs/DiagnosticReports"
        def remove_system_reports():
            if reports.is_dir():
                for report in reports.glob(self.binary.name + "-*.ips"):
                    report.unlink()
        self.addCleanup(remove_system_reports)
        subprocess.run(["cc", "-std=c11", "-D_GNU_SOURCE", "-Wall", "-Wextra", "-Werror", "-fno-omit-frame-pointer", str(source), "-o", str(self.binary)], check=True)

    def test_fatal_abort_is_recorded_and_still_terminates(self):
        self.assert_crash("abort", signal.SIGABRT)

    def test_fatal_segv_is_recorded_and_still_terminates(self):
        self.assert_crash("segv", signal.SIGSEGV)

    def assert_crash(self, mode, expected):
        path = self.root / "native.pending"
        result = subprocess.run([str(self.binary), str(path), mode], capture_output=True)
        self.assertEqual(result.returncode, -expected)
        record = path.read_text()
        self.assertIn("native fatal signal\n", record)
        self.assertIn(f"0x{expected:016x}\n", record)
        self.assertIn("stack (raw addresses)\n", record)
        self.assertGreater(len(record.splitlines()), 4)
        self.assertLessEqual(path.stat().st_size, 1024)
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)

    def test_competing_fatal_handler_preserves_winning_record(self):
        path = self.root / "native.pending"
        result = subprocess.run([str(self.binary), str(path), "loser"], capture_output=True)
        self.assertEqual(result.returncode, -signal.SIGABRT)
        self.assertEqual(path.read_text(), "complete winning record\n")

    def test_uninstall_leaves_no_crash_record(self):
        path = self.root / "native.pending"
        result = subprocess.run([str(self.binary), str(path), "uninstall"], capture_output=True)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(path.read_bytes(), b"")

    def test_install_error_surfaces(self):
        result = subprocess.run([str(self.binary), str(self.root / "absent/native.pending"), "uninstall"], capture_output=True)
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
